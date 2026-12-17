#!/usr/bin/env bash
# Copyright 2026 ETF2L Contributors, davenonymous
#
# Run by the Fan out workflow: starts .github/workflows/tf2-update.yml with the
# input tf2_version in every repository the GitHub App is installed on, on the
# repository's default branch. Suspended installations and archived or disabled
# repositories are left out. Up to FAN_OUT_PARALLEL_INSTALLATIONS installations
# are handled at the same time, the repositories of one installation one after
# another.
#
# Every repository ends in one of three counts:
#   started     GitHub accepted the start (2xx)
#   not set up  GitHub refused it for the repository's own state: no
#               tf2-update.yml (404), no workflow_dispatch trigger or no
#               tf2_version input (422), or any other 4xx not listed below
#   failed      GitHub gave no answer, or one that may pass when repeated:
#               401, 408, 429, 5xx, a 403 that carries retry-after or
#               x-ratelimit-remaining: 0 (a rate limit), anything else
# Such an answer is repeated up to MAX_ATTEMPTS times, after what GitHub's
# retry-after or x-ratelimit-reset asks for, otherwise after RETRY_DELAY
# seconds doubled with every attempt, never after more than MAX_RETRY_DELAY
# seconds; a 401 gets a fresh token first. An installation whose token or
# repository list cannot be read is counted as gone when GitHub answers 404 (it
# was uninstalled since the listing), otherwise as failed after the same
# retries. An installation whose fan-out stopped on an error, such as an answer
# that is not JSON, is counted as failed too. The installation token asks for Actions: write only and is renewed
# when it is older than 50 minutes, before its one hour lifetime ends.
#
# Prints counts only, never the name of an account or a repository: the log of
# a public repository must not list who installed the app. Tokens never appear
# among curl's arguments; under GitHub Actions (GITHUB_ACTIONS set) each
# installation token is masked in the log. Failed repositories and
# installations print a ::warning:: line and leave the exit code at 0: they
# miss this version, and the others are not started a second time, so no
# installation can fail the run. It fails only when the fan-out cannot work at
# all: the key does not sign or the installations cannot be listed. Every
# request gives up after 30 seconds, 10 of them for the connection.
#
# usage: fan-out.sh [-h | --help]
# Environment:
#   APP_CLIENT_ID        the client ID of the GitHub App
#   APP_PRIVATE_KEY      its private key, the PEM file's contents
#   TF2_VERSION          the TF2 version to announce, digits only
#   FAN_OUT_RETRY_DELAY  seconds before the first retry, 10 by default; tests
#                        set it to 0 to run without waiting
#   FAN_OUT_PARALLEL_INSTALLATIONS
#                        how many installations to handle at the same time,
#                        1 to 999, 8 when unset or empty
# Needs curl, jq and openssl, and bash 4.3 or later.
#
# Exit codes:
#   0  the workflows were started, apart from failed repositories and
#      installations
#   1  the fan-out could not work, or the environment or a tool is missing
#   2  wrong arguments
set -euo pipefail

GITHUB_API=https://api.github.com
WORKFLOW_FILE=tf2-update.yml
PAGE_SIZE=100
MAX_ATTEMPTS=4
RETRY_DELAY=${FAN_OUT_RETRY_DELAY:-10}
MAX_RETRY_DELAY=120
PARALLEL_INSTALLATIONS=${FAN_OUT_PARALLEL_INSTALLATIONS:-8}
TOKEN_RENEWAL_AGE=$((50 * 60))

die() {
	echo "${0##*/}: $*" >&2
	exit 1
}

usage() {
	cat <<- 'EOF'
		usage: fan-out.sh [-h | --help]
		Starts .github/workflows/tf2-update.yml with the input tf2_version in every
		repository the GitHub App is installed on. Takes no arguments; reads
		  APP_CLIENT_ID        the client ID of the GitHub App
		  APP_PRIVATE_KEY      its private key, the PEM file's contents
		  TF2_VERSION          the TF2 version to announce, digits only
		  FAN_OUT_RETRY_DELAY  seconds before the first retry, 10 by default
		  FAN_OUT_PARALLEL_INSTALLATIONS
		                       installations at the same time, 8 by default
		Exits 0 when it went through every installation, also when some
		repositories or installations failed; 1 when the fan-out could not work;
		2 on wrong arguments.
	EOF
}

if [ $# -gt 0 ]; then
	case $1 in
		-h | --help)
			usage
			exit 0
			;;
		*)
			usage >&2
			exit 2
			;;
	esac
fi

for tool in curl jq openssl; do
	command -v "$tool" > /dev/null || die "needs $tool, which is not installed"
done

[ -n "${APP_CLIENT_ID:-}" ] || die "APP_CLIENT_ID must be set"
[ -n "${APP_PRIVATE_KEY:-}" ] || die "APP_PRIVATE_KEY must be set"
[[ ${TF2_VERSION:-} =~ ^[0-9]+$ ]] || die "TF2_VERSION must be a number"
[[ $RETRY_DELAY =~ ^[0-9]{1,4}$ ]] || die "FAN_OUT_RETRY_DELAY must be a number of seconds"
[[ $PARALLEL_INSTALLATIONS =~ ^[1-9][0-9]{0,2}$ ]] \
	|| die "FAN_OUT_PARALLEL_INSTALLATIONS must be a number from 1 to 999"

base64url() {
	openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# A token that identifies the app itself, valid for nine minutes. Made anew for
# every request, so that a long run never uses an expired one.
app_token() {
	local now header claims signature
	now=$(date +%s)
	header=$(printf '{"alg":"RS256","typ":"JWT"}' | base64url)
	claims=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$APP_CLIENT_ID" | base64url)
	signature=$(printf '%s.%s' "$header" "$claims" \
		| openssl dgst -sha256 -sign <(printf '%s\n' "$APP_PRIVATE_KEY") | base64url) || return 1
	[ -n "$signature" ] || return 1
	echo "$header.$claims.$signature"
}

# github_request TOKEN METHOD URL [BODY]
# One request to GitHub's API, not repeated. Prints the body of the answer and
# then, as the last line,
#   STATUS|RETRY_AFTER|RATELIMIT_REMAINING|RATELIMIT_RESET|CURL_EXIT
# with the values of those headers, empty when absent. STATUS is 000 when
# there was no answer. curl's own messages are not shown: the status says
# enough, and they could carry a URL with a repository's name. The headers
# reach curl through a file, so that the token is not among its arguments,
# which every process on the machine can read.
github_request() {
	local token=$1 method=$2 url=$3 body=${4:-}
	local data=()
	[ -z "$body" ] || data=(--data-binary "$body")
	curl -s --connect-timeout 10 --max-time 30 -X "$method" \
		-H @<(printf '%s\n' \
			"Authorization: Bearer $token" \
			'Accept: application/vnd.github+json' \
			'X-GitHub-Api-Version: 2022-11-28') \
		"${data[@]}" \
		-w '\n%{http_code}|%header{retry-after}|%header{x-ratelimit-remaining}|%header{x-ratelimit-reset}|%{exitcode}' \
		"$url" || true
}

# classify STATUS RETRY_AFTER RATELIMIT_REMAINING
# success, refused (a repeat would be refused again: the state of the
# repository or installation) or transient (a repeat may pass).
classify() {
	local status=$1 retry_after=$2 ratelimit_remaining=$3
	case $status in
		2??) echo success ;;
		000 | 401 | 408 | 429 | 5??) echo transient ;;
		403)
			if [ -n "$retry_after" ] || [ "$ratelimit_remaining" = 0 ]; then
				echo transient
			else
				echo refused
			fi
			;;
		4??) echo refused ;;
		*) echo transient ;;
	esac
}

# retry_delay ATTEMPT RETRY_AFTER RATELIMIT_REMAINING RATELIMIT_RESET
# Seconds to wait before the next attempt: what GitHub asks for, otherwise
# RETRY_DELAY doubled with every attempt; never more than MAX_RETRY_DELAY.
retry_delay() {
	local attempt=$1 retry_after=$2 ratelimit_remaining=$3 ratelimit_reset=$4 delay
	if [[ $retry_after =~ ^[0-9]{1,9}$ ]]; then
		delay=$((10#$retry_after))
	elif [ "$ratelimit_remaining" = 0 ] && [[ $ratelimit_reset =~ ^[0-9]{1,12}$ ]]; then
		delay=$((10#$ratelimit_reset - $(date +%s)))
	else
		delay=$((RETRY_DELAY * 2 ** (attempt - 1)))
	fi
	if ((delay < 0)); then
		delay=0
	fi
	if ((delay > MAX_RETRY_DELAY)); then
		delay=$MAX_RETRY_DELAY
	fi
	echo "$delay"
}

# describe_answer STATUS CURL_EXIT
# The answer as the log may show it: its status, never the request.
describe_answer() {
	local status=$1 curl_exit=$2
	if [ "$status" = 000 ]; then
		echo "no answer (curl exit $curl_exit)"
	else
		echo "HTTP $status"
	fi
}

# The installation that requests with the credential "installation" act for,
# its token and when that was issued.
installation='' installation_token='' installation_token_issued=0

# The answer to the last call of send.
reply_status='' reply_body='' reply_outcome=''

installation_token_is_fresh() {
	[ -n "$installation_token" ] && (($(date +%s) - installation_token_issued < TOKEN_RENEWAL_AGE))
}

# Gets a token for the current installation that may start workflows and do
# nothing else. Sets reply_outcome to success, gone (GitHub no longer knows the
# installation) or failed.
renew_installation_token() {
	installation_token=''
	send app POST "$GITHUB_API/app/installations/$installation/access_tokens" '{"permissions":{"actions":"write"}}'
	if [ "$reply_outcome" = refused ] && [ "$reply_status" = 404 ]; then
		reply_outcome=gone
	elif [ "$reply_outcome" != success ]; then
		reply_outcome=failed
	fi
	[ "$reply_outcome" = success ] || return 1
	installation_token=$(jq -r '.token // empty' <<< "$reply_body") \
		|| die "GitHub answered a token request with something that is not JSON"
	[ -n "$installation_token" ] || die "GitHub answered a token request without a token"
	installation_token_issued=$(date +%s)
	if [ -n "${GITHUB_ACTIONS:-}" ]; then
		echo "::add-mask::$installation_token"
	fi
}

# send CREDENTIAL METHOD URL [BODY]
# Sends a request as the app (CREDENTIAL app) or as the current installation
# (installation) until GitHub gives an answer that is not transient, at most
# MAX_ATTEMPTS times. Sets reply_status, reply_body and reply_outcome: success,
# refused, failed (still transient after the last attempt) or, as the
# installation, gone (its token could not be renewed because GitHub no longer
# knows it).
send() {
	local credential=$1 method=$2 url=$3 body=${4:-}
	local attempt token answer retry_after ratelimit_remaining ratelimit_reset curl_exit delay
	for ((attempt = 1; ; attempt++)); do
		if [ "$credential" = app ]; then
			token=$(app_token) || die "cannot sign a token with APP_PRIVATE_KEY"
		else
			installation_token_is_fresh || renew_installation_token || return 0
			token=$installation_token
		fi
		answer=$(github_request "$token" "$method" "$url" "$body")
		reply_body=${answer%$'\n'*}
		IFS='|' read -r reply_status retry_after ratelimit_remaining ratelimit_reset curl_exit <<< "${answer##*$'\n'}"
		[[ $reply_status =~ ^[0-9]{3}$ ]] || die "curl reported no HTTP status"
		reply_outcome=$(classify "$reply_status" "$retry_after" "$ratelimit_remaining")
		[ "$reply_outcome" = transient ] || return 0

		if ((attempt >= MAX_ATTEMPTS)); then
			echo "GitHub gave $(describe_answer "$reply_status" "$curl_exit") $attempt times, giving up" >&2
			reply_outcome=failed
			return 0
		fi
		if [ "$credential" = installation ] && [ "$reply_status" = 401 ]; then
			installation_token=''
		fi
		delay=$(retry_delay "$attempt" "$retry_after" "$ratelimit_remaining" "$ratelimit_reset")
		echo "GitHub gave $(describe_answer "$reply_status" "$curl_exit"), trying again in $delay s" >&2
		sleep "$delay"
	done
}

# Fills installations with the IDs of the app's installations that are not
# suspended.
installations=()
list_installations() {
	local page=1 ids count
	installations=()
	while :; do
		send app GET "$GITHUB_API/app/installations?per_page=$PAGE_SIZE&page=$page"
		[ "$reply_outcome" = success ] || return 1
		ids=$(jq -r '.[] | select(.suspended_at == null) | .id' <<< "$reply_body") \
			|| die "GitHub answered the list of installations with something that is not one"
		count=$(jq length <<< "$reply_body") || die "cannot count the installations GitHub listed"
		[ -z "$ids" ] || mapfile -t -O "${#installations[@]}" installations <<< "$ids"
		[ "$count" -eq "$PAGE_SIZE" ] || return 0
		page=$((page + 1))
	done
}

# Fills repositories with "OWNER/NAME BRANCH" for every repository of the
# current installation that can run workflows, with its default branch. Sets
# reply_outcome to gone when GitHub no longer knows the installation.
repositories=()
list_repositories() {
	local page=1 entries count
	repositories=()
	while :; do
		send installation GET "$GITHUB_API/installation/repositories?per_page=$PAGE_SIZE&page=$page"
		if [ "$reply_outcome" = refused ] && [ "$reply_status" = 404 ]; then
			reply_outcome=gone
		fi
		[ "$reply_outcome" = success ] || return 1
		entries=$(jq -r '.repositories[] | select((.archived or .disabled) | not) | "\(.full_name) \(.default_branch)"' \
			<<< "$reply_body") || die "GitHub answered a list of repositories with something that is not one"
		count=$(jq '.repositories | length' <<< "$reply_body") || die "cannot count the repositories GitHub listed"
		[ -z "$entries" ] || mapfile -t -O "${#repositories[@]}" repositories <<< "$entries"
		[ "$count" -eq "$PAGE_SIZE" ] || return 0
		page=$((page + 1))
	done
}

# start_workflow REPOSITORY BRANCH
start_workflow() {
	local repository=$1 branch=$2 body
	body=$(jq -cn --arg ref "$branch" --arg version "$TF2_VERSION" '{ref: $ref, inputs: {tf2_version: $version}}')
	send installation POST "$GITHUB_API/repos/$repository/actions/workflows/$WORKFLOW_FILE/dispatches" "$body"
}

# fan_out_installation ID COUNTS_FILE
# Starts the workflow in every repository of the installation, and then writes
# its counts to COUNTS_FILE in one line:
#   STARTED NOT_SET_UP FAILED_REPOSITORIES GONE_INSTALLATIONS FAILED_INSTALLATIONS
# Runs in a background subshell of its own, so the installation and its token
# stay there. When it stops on an error, it writes no counts, and the
# installation counts as failed.
fan_out_installation() {
	installation=$1
	local counts_file=$2 started=0 not_set_up=0 failed_repositories=0 entry repository branch
	installation_token=''
	if ! list_repositories; then
		case $reply_outcome in
			gone) echo '0 0 0 1 0' > "$counts_file" ;;
			*) echo '0 0 0 0 1' > "$counts_file" ;;
		esac
		return 0
	fi
	for entry in "${repositories[@]}"; do
		read -r repository branch <<< "$entry"
		start_workflow "$repository" "$branch"
		case $reply_outcome in
			success) started=$((started + 1)) ;;
			refused) not_set_up=$((not_set_up + 1)) ;;
			failed) failed_repositories=$((failed_repositories + 1)) ;;
			gone)
				echo "$started $not_set_up $failed_repositories 1 0" > "$counts_file"
				return 0
				;;
		esac
	done
	echo "$started $not_set_up $failed_repositories 0 0" > "$counts_file"
}

list_installations || die "cannot list the installations of the app, the last answer was HTTP $reply_status"

counts_directory=$(mktemp -d) || die "cannot create a temporary directory"
trap 'rm -rf -- "$counts_directory"' EXIT

running=0
for id in "${installations[@]}"; do
	if ((running >= PARALLEL_INSTALLATIONS)); then
		# The installation's own counts tell how it ended, not its exit code.
		wait -n || true
		running=$((running - 1))
	fi
	fan_out_installation "$id" "$counts_directory/$id" &
	running=$((running + 1))
done
wait

started=0 not_set_up=0 failed_repositories=0 gone_installations=0 failed_installations=0
for id in "${installations[@]}"; do
	# Stopped on an error: its message is in the log, the rest is unknown.
	if [ ! -s "$counts_directory/$id" ]; then
		failed_installations=$((failed_installations + 1))
		continue
	fi
	read -r installation_started installation_not_set_up installation_failed_repositories installation_gone \
		installation_failed < "$counts_directory/$id"
	started=$((started + installation_started))
	not_set_up=$((not_set_up + installation_not_set_up))
	failed_repositories=$((failed_repositories + installation_failed_repositories))
	gone_installations=$((gone_installations + installation_gone))
	failed_installations=$((failed_installations + installation_failed))
done

echo "TF2 $TF2_VERSION: started $started workflows"
echo "Repositories: $not_set_up not set up, $failed_repositories failed"
echo "Installations: $gone_installations gone, $failed_installations failed"
if ((failed_repositories > 0 || failed_installations > 0)); then
	echo "::warning::$failed_repositories repositories and $failed_installations installations failed;" \
		"their workflows were not started for TF2 $TF2_VERSION"
fi
