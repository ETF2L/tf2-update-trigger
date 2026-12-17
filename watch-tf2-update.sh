#!/usr/bin/env bash
# Copyright 2026 ETF2L Contributors, davenonymous
#
# Run by cron outside GitHub, every minute: asks Steam for the latest TF2
# version and starts the Fan out workflow (.github/workflows/fan-out.yml) with
# it when it is newer than the one in STATE. TF2's version only grows, so a
# lower one, as Steam's servers may report while an update spreads among them,
# is reported and starts nothing. STATE is only rewritten once GitHub accepted
# the start, so a start that failed is repeated by the next run. A missing
# STATE is written with the current version and starts nothing, so that
# setting the job up announces no update; a STATE that holds no version is an
# error. Every run says whether nothing changed, Steam reported an older
# version or it started the workflow, and for which version.
#
# One run at a time: a run holds the lock STATE.lock from before it asks Steam
# until it ends, and a run that finds it held says so and exits 0, so that a
# slow run is never overtaken by the next minute's. STATE is replaced in one
# step by a file written next to it, which is removed when writing fails. Every
# request gives up after 30 seconds, 10 of them for the connection. The token
# reaches curl through a file, never among its arguments, which every process
# on the machine can read. When GitHub refuses the start, its message is
# logged on one line.
#
# usage: watch-tf2-update.sh --state FILE [--repo OWNER/NAME] [--ref BRANCH]
#                            [--syslog]
#        watch-tf2-update.sh -h | --help
#   --state   where to keep the version announced last
#   --repo    the repository whose workflow to start, etf2l/tf2-update-trigger
#             by default
#   --ref     the branch whose workflow file to run, main by default
#   --syslog  write to syslog with the tag watch-tf2-update instead of stdout
#             and stderr: what stdout would get at the default priority, what
#             stderr would get at user.err. Wrong arguments and a missing
#             logger are still reported on stderr.
# Environment:
#   GITHUB_TOKEN  a token that may start the repository's workflows (a
#                 fine-grained token with Actions: write)
# Needs curl 7.76 or later, jq and flock, and logger with --syslog.
#
# Exit codes:
#   0  nothing changed, Steam reported an older version, the first version was
#      noted, the workflow was started, or another run holds the lock
#   1  Steam or GitHub failed, STATE cannot be read or written or holds no
#      version, or GITHUB_TOKEN or a tool is missing
#   2  wrong arguments
set -euo pipefail

# Asked for version 0, Steam reports the latest one as required_version.
TF2_UP_TO_DATE_CHECK='https://api.steampowered.com/ISteamApps/UpToDateCheck/v1/?appid=440&version=0'
GITHUB_API=https://api.github.com
WORKFLOW_FILE=fan-out.yml
DEFAULT_REPOSITORY=etf2l/tf2-update-trigger
DEFAULT_REF=main
SYSLOG_TAG=watch-tf2-update
# The longest message of GitHub's that is logged, in characters.
MAX_MESSAGE_LENGTH=500

die() {
	echo "${0##*/}: $*" >&2
	exit 1
}

usage() {
	cat <<- 'EOF'
		usage: watch-tf2-update.sh --state FILE [--repo OWNER/NAME] [--ref BRANCH]
		                           [--syslog]
		       watch-tf2-update.sh -h | --help
		Asks Steam for the latest TF2 version and starts the Fan out workflow with
		it when it is newer than the one in FILE.
		  --state   where to keep the version announced last
		  --repo    the repository whose workflow to start, etf2l/tf2-update-trigger
		            by default
		  --ref     the branch whose workflow file to run, main by default
		  --syslog  write to syslog with the tag watch-tf2-update
		Reads GITHUB_TOKEN, a token that may start the repository's workflows.
		Exits 0 when it ran or another run holds the lock, 1 on a failure, 2 on
		wrong arguments.
	EOF
}

# Reports wrong arguments with the usage and exits 2.
usage_error() {
	echo "${0##*/}: $*" >&2
	usage >&2
	exit 2
}

state='' repo=$DEFAULT_REPOSITORY ref=$DEFAULT_REF syslog=false
while [ $# -gt 0 ]; do
	case $1 in
		-h | --help)
			usage
			exit 0
			;;
		--state)
			[ $# -ge 2 ] || usage_error "--state needs a file"
			state=$2
			shift 2
			;;
		--repo)
			[ $# -ge 2 ] || usage_error "--repo needs a repository"
			repo=$2
			shift 2
			;;
		--ref)
			[ $# -ge 2 ] || usage_error "--ref needs a branch"
			ref=$2
			shift 2
			;;
		--syslog)
			syslog=true
			shift
			;;
		*) usage_error "unknown argument $1" ;;
	esac
done
[ -n "$state" ] || usage_error "--state must name a file"
[[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage_error "--repo must name a repository as OWNER/NAME"
[ -n "$ref" ] || usage_error "--ref must name a branch"

if [ "$syslog" = true ]; then
	command -v logger > /dev/null || die "needs logger for --syslog, which is not installed"
	exec > >(logger -t "$SYSLOG_TAG") 2> >(logger -t "$SYSLOG_TAG" -p user.err)
fi

for tool in curl jq flock; do
	command -v "$tool" > /dev/null || die "needs $tool, which is not installed"
done
[ -n "${GITHUB_TOKEN:-}" ] || die "GITHUB_TOKEN must be set"

state_directory=$(dirname -- "$state")
mkdir -p -- "$state_directory" || die "cannot create $state_directory"

# Taken before Steam is asked, held until the script ends: the descriptor is
# closed with it.
exec {lock}>> "$state.lock" || die "cannot open $state.lock"
if ! flock -n "$lock"; then
	echo "Another run still holds $state.lock, leaving the check to it"
	exit 0
fi

# The file write_state writes before it replaces STATE with it, removed when
# the script ends before that.
state_draft=''
trap '[ -z "$state_draft" ] || rm -f -- "$state_draft"' EXIT

latest_tf2_version() {
	local version
	version=$(curl -fsSL --connect-timeout 10 --max-time 30 "$TF2_UP_TO_DATE_CHECK" \
		| jq -r '.response.required_version // empty') \
		|| die "cannot read $TF2_UP_TO_DATE_CHECK"
	[[ $version =~ ^[0-9]+$ ]] || die "$TF2_UP_TO_DATE_CHECK reports no TF2 version"
	echo "$version"
}

# compare_versions A B
# Prints newer, same or older: how version A stands to version B. Both are
# digits only, of any length and with any leading zeros, so they are compared
# as text: without leading zeros the longer one is newer, and two of the same
# length compare digit by digit in the C locale. As numbers, bash would
# overflow on more than 18 digits.
compare_versions() {
	local LC_ALL=C a=${1#"${1%%[!0]*}"} b=${2#"${2%%[!0]*}"}
	if ((${#a} > ${#b})); then
		echo newer
	elif ((${#a} < ${#b})); then
		echo older
	elif [[ $a > $b ]]; then
		echo newer
	elif [[ $a < $b ]]; then
		echo older
	else
		echo same
	fi
}

# Replaces STATE with the version given in one step, so that it is never seen
# half written.
write_state() {
	local version=$1
	state_draft=$(mktemp -- "$state.XXXXXX") || die "cannot create a file in $state_directory"
	echo "$version" > "$state_draft" || die "cannot write $state_draft"
	chmod 644 -- "$state_draft" || die "cannot make $state_draft readable"
	mv -f -- "$state_draft" "$state" || die "cannot replace $state"
	state_draft=''
}

# start_fan_out VERSION
# Starts the Fan out workflow of the repository on the branch REF with the
# input tf2_version. Fails when GitHub gives no answer or refuses, and then
# prints the body of the refusal, if any. The headers reach curl through a
# file, so that the token is not among its arguments.
start_fan_out() {
	local version=$1 body
	body=$(jq -cn --arg ref "$ref" --arg version "$version" '{ref: $ref, inputs: {tf2_version: $version}}') \
		|| die "cannot build the request to start the Fan out workflow"
	curl -sSL --fail-with-body --connect-timeout 10 --max-time 30 -X POST \
		-H @<(printf '%s\n' \
			"Authorization: Bearer $GITHUB_TOKEN" \
			'Accept: application/vnd.github+json' \
			'X-GitHub-Api-Version: 2022-11-28') \
		--data-binary "$body" \
		"$GITHUB_API/repos/$repo/actions/workflows/$WORKFLOW_FILE/dispatches"
}

# github_message ANSWER
# GitHub's message from the body of a refusal, on one line and at most
# MAX_MESSAGE_LENGTH characters long: the field "message" when the body is JSON
# with one, otherwise the body itself. Empty when the body is.
github_message() {
	local answer=$1 message
	message=$(jq -r '.message? // empty' <<< "$answer" 2> /dev/null) || message=''
	[ -n "$message" ] || message=$answer
	message=${message//[$'\r\n\t']/ }
	echo "${message:0:MAX_MESSAGE_LENGTH}"
}

latest=$(latest_tf2_version)

if [ ! -e "$state" ]; then
	write_state "$latest"
	echo "No version known yet, noted TF2 $latest without starting the Fan out workflow"
	exit 0
fi

announced=$(< "$state") || die "cannot read $state"
[[ $announced =~ ^[0-9]+$ ]] || die "$state holds no TF2 version, only digits belong there"

case $(compare_versions "$latest" "$announced") in
	same)
		echo "No change, TF2 is at $latest"
		exit 0
		;;
	older)
		echo "Steam reports an older version, TF2 $latest, than the $announced announced last; started nothing"
		exit 0
		;;
esac

if ! answer=$(start_fan_out "$latest"); then
	message=$(github_message "$answer")
	die "cannot start the Fan out workflow of $repo on $ref for TF2 $latest${message:+, GitHub answered: $message}"
fi
write_state "$latest"
echo "Started the Fan out workflow of $repo on $ref for TF2 $latest (was $announced)"
