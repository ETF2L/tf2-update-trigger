#!/usr/bin/env bash
# Copyright 2026 ETF2L Contributors, davenonymous
#
# Tests of scripts/fan-out.sh, with the stub curl of lib.sh answering for
# GitHub's API, a throwaway key of the app and no waiting between retries.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly FAN_OUT=$REPO_DIR/scripts/fan-out.sh
readonly CLIENT_ID=Iv23liTestClientId
readonly VERSION=11345174

# installations PAGE [ID[:suspended]]...
# The page of the app's installations with those IDs.
installations() {
	local page=$1 entries='' entry
	shift
	for entry in "$@"; do
		if [[ $entry == *:suspended ]]; then
			entries+="{\"id\":${entry%:suspended},\"suspended_at\":\"2026-01-01T00:00:00Z\"},"
		else
			entries+="{\"id\":$entry,\"suspended_at\":null},"
		fi
	done
	reply GET "$GITHUB_API/app/installations?per_page=100&page=$page" 200 "[${entries%,}]"
}

# installation_token ID TOKEN
# GitHub gives the token for the installation, next time it is asked.
installation_token() {
	local id=$1 token=$2
	reply POST "$GITHUB_API/app/installations/$id/access_tokens" 201 \
		"{\"token\":\"$token\",\"expires_at\":\"2026-12-17T13:00:00Z\",\"permissions\":{\"actions\":\"write\"}}"
}

# repositories TOKEN PAGE [OWNER/NAME[:BRANCH][:archived|:disabled]]...
# The page of the repositories of the installation whose token is given, on
# the branch main unless another is named.
repositories() {
	local token=$1 page=$2 entries='' entry name branch state archived disabled
	shift 2
	for entry in "$@"; do
		IFS=: read -r name branch state <<< "$entry"
		[[ $branch != archived && $branch != disabled ]] || { state=$branch branch=''; }
		archived=false disabled=false
		[ "$state" != archived ] || archived=true
		[ "$state" != disabled ] || disabled=true
		entries+=$(jq -cn --arg name "$name" --arg branch "${branch:-main}" \
			--argjson archived "$archived" --argjson disabled "$disabled" \
			'{full_name: $name, default_branch: $branch, archived: $archived, disabled: $disabled}'),
	done
	reply -t "$token" GET "$GITHUB_API/installation/repositories?per_page=100&page=$page" 200 \
		"{\"total_count\":$#,\"repositories\":[${entries%,}]}"
}

# The URL that starts tf2-update.yml in the repository.
dispatches() {
	echo "$GITHUB_API/repos/$1/actions/workflows/tf2-update.yml/dispatches"
}

# Runs fan-out.sh as the Fan out workflow does, with a new key of the app in
# $work/app.pem, and checks that it only sent requests it had answers for.
# GITHUB_ACTIONS is passed on only when the test sets it, and
# FAN_OUT_PARALLEL_INSTALLATIONS only when the test sets PARALLEL_UNDER_TEST.
run_fan_out() {
	install_curl_stub
	[ -f "$work/app.pem" ] || openssl genrsa -out "$work/app.pem" 2048 2> /dev/null
	APP_CLIENT_ID=$CLIENT_ID APP_PRIVATE_KEY=$(< "$work/app.pem") TF2_VERSION=$VERSION FAN_OUT_RETRY_DELAY=0 \
		GITHUB_ACTIONS=${GITHUB_ACTIONS_UNDER_TEST:-} FAN_OUT_PARALLEL_INSTALLATIONS=${PARALLEL_UNDER_TEST:-} \
		run_script "$FAN_OUT" "$@"
	check_requests_expected
}

# The requests that started a workflow: URL, token and body.
started_workflows() {
	requests | awk -F '\t' '$2 ~ /\/dispatches$/ { print $2 " " $3 " " $4 }'
}

# How many requests went to the URL.
count_requests() {
	requests | awk -F '\t' -v url="$1" '$2 == url' | wc -l
}

# The warning line fan-out.sh prints after the summary when repositories or
# installations failed.
warning() {
	local repositories=$1 installations=$2
	echo "::warning::$repositories repositories and $installations installations failed;" \
		"their workflows were not started for TF2 $VERSION"
}

# Decodes the base64url text of a part of a JWT.
base64url_decode() {
	local text
	text=$(tr -- '-_' '+/' <<< "$1")
	while ((${#text} % 4 != 0)); do
		text+='='
	done
	openssl base64 -d -A <<< "$text"
}

# The summary fan-out.sh prints at its end.
summary() {
	local started=$1 not_set_up=$2 failed_repositories=$3 gone=$4 failed_installations=$5
	printf '%s\n' "TF2 $VERSION: started $started workflows" \
		"Repositories: $not_set_up not set up, $failed_repositories failed" \
		"Installations: $gone gone, $failed_installations failed"
}

starts_the_workflow_on_every_default_branch() {
	installations 1 11 12
	installation_token 11 ghs_eleven
	installation_token 12 ghs_twelve
	repositories ghs_eleven 1 one/a one/b:develop
	repositories ghs_twelve 1 two/c
	reply POST "$(dispatches one/a)" 204
	reply POST "$(dispatches one/b)" 204
	reply POST "$(dispatches two/c)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 3 0 0 0 0)" "summary"
	# Installations run at the same time, so only the order within one is fixed.
	check_eq "$(started_workflows | grep ghs_eleven)" \
		"$(dispatches one/a) ghs_eleven {\"ref\":\"main\",\"inputs\":{\"tf2_version\":\"$VERSION\"}}
$(dispatches one/b) ghs_eleven {\"ref\":\"develop\",\"inputs\":{\"tf2_version\":\"$VERSION\"}}" \
		"started workflows of the first installation"
	check_eq "$(started_workflows | grep ghs_twelve)" \
		"$(dispatches two/c) ghs_twelve {\"ref\":\"main\",\"inputs\":{\"tf2_version\":\"$VERSION\"}}" \
		"started workflows of the second installation"
	check_eq "$(requests | awk -F '\t' '/access_tokens/ { print $2 " " $4 }' | sort)" \
		"$GITHUB_API/app/installations/11/access_tokens {\"permissions\":{\"actions\":\"write\"}}
$GITHUB_API/app/installations/12/access_tokens {\"permissions\":{\"actions\":\"write\"}}" "token requests"
	local headers
	headers=$(< "$work/curl/headers")
	check_contains "$headers" "POST $(dispatches two/c): Accept: application/vnd.github+json" "Accept header"
	check_contains "$headers" "POST $(dispatches two/c): X-GitHub-Api-Version: 2022-11-28" "API version header"
}

reads_a_second_page_of_installations_at_exactly_100() {
	# Suspended installations count for the page, so that page 1 is full.
	local page=() id
	for ((id = 1; id < 100; id++)); do
		page+=("$id:suspended")
	done
	installations 1 "${page[@]}" 100
	installations 2 101
	installation_token 100 ghs_hundred
	installation_token 101 ghs_hundred_one
	repositories ghs_hundred 1 one/a
	repositories ghs_hundred_one 1 two/b
	reply POST "$(dispatches one/a)" 204
	reply POST "$(dispatches two/b)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 2 0 0 0 0)" "summary"
	check_eq "$(count_requests "$GITHUB_API/app/installations?per_page=100&page=2")" 1 "requests of page 2"
}

reads_a_second_page_of_repositories_at_exactly_100() {
	# Archived repositories count for the page, so that page 1 is full.
	local page=() number
	for ((number = 1; number < 100; number++)); do
		page+=("one/archived-$number:archived")
	done
	installations 1 11
	installation_token 11 ghs_eleven
	repositories ghs_eleven 1 "${page[@]}" one/a
	repositories ghs_eleven 2 one/b
	reply POST "$(dispatches one/a)" 204
	reply POST "$(dispatches one/b)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 2 0 0 0 0)" "summary"
	check_eq "$(count_requests "$GITHUB_API/installation/repositories?per_page=100&page=2")" 1 "requests of page 2"
}

leaves_out_suspended_installations_and_archived_or_disabled_repositories() {
	installations 1 11 12:suspended
	installation_token 11 ghs_eleven
	repositories ghs_eleven 1 one/archived:archived one/a one/disabled:develop:disabled
	reply POST "$(dispatches one/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 0 0)" "summary"
	check_eq "$(started_workflows | cut -d ' ' -f 1)" "$(dispatches one/a)" "started workflows"
	check_eq "$(count_requests "$GITHUB_API/app/installations/12/access_tokens")" 0 "token requests of the suspended one"
}

counts_404_and_422_as_not_set_up() {
	installations 1 11
	installation_token 11 ghs_eleven
	repositories ghs_eleven 1 one/no-file one/no-input one/other one/a
	reply POST "$(dispatches one/no-file)" 404 '{"message":"Not Found"}'
	reply POST "$(dispatches one/no-input)" 422 '{"message":"Unexpected inputs provided: [\"tf2_version\"]"}'
	reply POST "$(dispatches one/other)" 403 '{"message":"Actions is disabled for this repository"}'
	reply POST "$(dispatches one/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 3 0 0 0)" "summary"
	check_eq "$(count_requests "$(dispatches one/no-file)")" 1 "attempts at a repository without the file"
	check_eq "$(count_requests "$(dispatches one/no-input)")" 1 "attempts at a repository without the input"
}

retries_a_transient_answer_and_then_starts() {
	installations 1 11
	installation_token 11 ghs_eleven
	repositories ghs_eleven 1 one/a
	reply POST "$(dispatches one/a)" 000
	reply -H 'x-ratelimit-remaining: 0' -H 'x-ratelimit-reset: 1' POST "$(dispatches one/a)" 403 \
		'{"message":"API rate limit exceeded"}'
	reply -H 'retry-after: 0' POST "$(dispatches one/a)" 429
	reply POST "$(dispatches one/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 0 0)" "summary"
	check_eq "$(count_requests "$(dispatches one/a)")" 4 "attempts"
	check_eq "$errors" "GitHub gave no answer (curl exit 28), trying again in 0 s
GitHub gave HTTP 403, trying again in 0 s
GitHub gave HTTP 429, trying again in 0 s" "messages"
}

renews_the_token_after_a_401() {
	installations 1 11
	installation_token 11 ghs_first
	installation_token 11 ghs_second
	repositories ghs_first 1 one/a
	reply -t ghs_first POST "$(dispatches one/a)" 401 '{"message":"Bad credentials"}'
	reply -t ghs_second POST "$(dispatches one/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 0 0)" "summary"
	check_eq "$(started_workflows | cut -d ' ' -f 2)" "ghs_first"$'\n'"ghs_second" "tokens of the attempts"
}

renews_a_token_older_than_50_minutes() {
	install_date_stub 1000000000
	installations 1 11
	installation_token 11 ghs_first
	installation_token 11 ghs_second
	repositories ghs_first 1 one/a one/b one/c
	reply -a 2900 POST "$(dispatches one/a)" 204
	reply -a 200 POST "$(dispatches one/b)" 204
	reply POST "$(dispatches one/c)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 3 0 0 0 0)" "summary"
	# The second start comes 2,900 seconds after the first token, the third 3,100.
	check_eq "$(started_workflows | cut -d ' ' -f 2)" "ghs_first"$'\n'"ghs_first"$'\n'"ghs_second" \
		"tokens of the starts"
}

warns_when_a_repository_stays_transient() {
	installations 1 11 12
	installation_token 11 ghs_eleven
	installation_token 12 ghs_twelve
	repositories ghs_eleven 1 one/a one/b
	repositories ghs_twelve 1 two/c
	reply POST "$(dispatches one/a)" 500
	reply POST "$(dispatches one/b)" 204
	reply POST "$(dispatches two/c)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 2 0 1 0 0)"$'\n'"$(warning 1 0)" "summary"
	check_eq "$(count_requests "$(dispatches one/a)")" 4 "attempts at the failing repository"
	check_contains "$errors" "GitHub gave HTTP 500 4 times, giving up" "message"
}

skips_an_installation_that_answers_404() {
	installations 1 11 12 13
	reply POST "$GITHUB_API/app/installations/11/access_tokens" 404 '{"message":"Not Found"}'
	installation_token 12 ghs_twelve
	installation_token 13 ghs_thirteen
	reply -t ghs_twelve GET "$GITHUB_API/installation/repositories?per_page=100&page=1" 404 '{"message":"Not Found"}'
	repositories ghs_thirteen 1 three/a
	reply POST "$(dispatches three/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 2 0)" "summary"
	check_eq "$(count_requests "$GITHUB_API/app/installations/11/access_tokens")" 1 "attempts at the token"
}

warns_when_an_installation_cannot_be_read() {
	installations 1 11 12
	reply POST "$GITHUB_API/app/installations/11/access_tokens" 500
	installation_token 12 ghs_twelve
	repositories ghs_twelve 1 two/a
	reply POST "$(dispatches two/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 0 1)"$'\n'"$(warning 0 1)" "summary"
}

counts_an_installation_that_stops_on_an_error_as_failed() {
	installations 1 11 12
	reply POST "$GITHUB_API/app/installations/11/access_tokens" 201 'not JSON'
	installation_token 12 ghs_twelve
	repositories ghs_twelve 1 two/a
	reply POST "$(dispatches two/a)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 0 0 1)"$'\n'"$(warning 0 1)" "summary"
	check_contains "$errors" "GitHub answered a token request with something that is not JSON" "message"
}

handles_installations_at_the_same_time() {
	installations 1 11 12
	installation_token 11 ghs_eleven
	installation_token 12 ghs_twelve
	repositories ghs_eleven 1 one/a
	repositories ghs_twelve 1 two/b
	# Answered only once the other installation started its repository.
	reply -w "$(dispatches two/b)" POST "$(dispatches one/a)" 204
	reply POST "$(dispatches two/b)" 204
	run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 2 0 0 0 0)" "summary"
	check_eq "$(count_requests "$(dispatches one/a)")" 1 "attempts at the waiting repository"
}

handles_one_installation_at_a_time_when_configured() {
	installations 1 11 12
	installation_token 11 ghs_eleven
	installation_token 12 ghs_twelve
	repositories ghs_eleven 1 one/a
	repositories ghs_twelve 1 two/b
	reply -w "$(dispatches two/b)" -l 1 POST "$(dispatches one/a)" 204
	reply POST "$(dispatches two/b)" 204
	PARALLEL_UNDER_TEST=1 run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$output" "$(summary 1 0 1 0 0)"$'\n'"$(warning 1 0)" "summary"
	check_eq "$(requests | awk -F '\t' '$2 ~ /\/dispatches$/ { print $2 }' | uniq)" \
		"$(dispatches one/a)"$'\n'"$(dispatches two/b)" "order of the starts"
}

refuses_a_wrong_number_of_parallel_installations() {
	local value
	for value in 0 1000 eight; do
		PARALLEL_UNDER_TEST=$value run_fan_out
		check_eq "$status" 1 "exit code with $value"
		check_contains "$errors" "FAN_OUT_PARALLEL_INSTALLATIONS must be a number from 1 to 999" "message with $value"
	done
	check_eq "$(requests)" '' "requests"
}

fails_when_the_installations_cannot_be_listed() {
	reply GET "$GITHUB_API/app/installations?per_page=100&page=1" 500
	run_fan_out
	check_eq "$status" 1 "exit code"
	check_eq "$output" '' "stdout"
	check_contains "$errors" "cannot list the installations of the app, the last answer was HTTP 500" "message"
	check_eq "$(count_requests "$GITHUB_API/app/installations?per_page=100&page=1")" 4 "attempts"
	check_eq "$(started_workflows)" '' "started workflows"
}

signs_a_jwt_with_the_client_id() {
	installations 1
	run_fan_out
	check_eq "$status" 0 "exit code"
	local jwt header claims signature now
	jwt=$(requests | awk -F '\t' 'NR == 1 { print $3 }')
	IFS=. read -r header claims signature <<< "$jwt"
	openssl rsa -in "$work/app.pem" -pubout -out "$work/app.pub" 2> /dev/null
	base64url_decode "$signature" > "$work/signature"
	printf '%s.%s' "$header" "$claims" \
		| openssl dgst -sha256 -verify "$work/app.pub" -signature "$work/signature" > /dev/null \
		|| check_failed "the signature does not verify against the app's key"
	check_eq "$(base64url_decode "$header")" '{"alg":"RS256","typ":"JWT"}' "header"
	now=$(date +%s)
	local iat exp iss
	read -r iat exp iss < <(base64url_decode "$claims" | jq -r '"\(.iat) \(.exp) \(.iss)"')
	check_eq "$iss" "$CLIENT_ID" "issuer"
	check_eq "$((exp - iat))" 600 "lifetime"
	((iat <= now && now - iat < 120)) || check_failed "iat $iat is not shortly before $now"
}

prints_no_token_and_no_repository_name() {
	installations 1 11 12 13
	installation_token 11 ghs_secret_eleven
	reply POST "$GITHUB_API/app/installations/12/access_tokens" 404 '{"message":"Not Found"}'
	installation_token 13 ghs_secret_thirteen
	reply -t ghs_secret_thirteen GET "$GITHUB_API/installation/repositories?per_page=100&page=1" 503
	repositories ghs_secret_eleven 1 hidden-owner/started hidden-owner/missing hidden-owner/broken
	reply POST "$(dispatches hidden-owner/started)" 204
	reply POST "$(dispatches hidden-owner/missing)" 404 '{"message":"Not Found"}'
	reply POST "$(dispatches hidden-owner/broken)" 000
	GITHUB_ACTIONS_UNDER_TEST=true run_fan_out
	check_eq "$status" 0 "exit code"
	check_eq "$(grep '^::add-mask::' <<< "$output" | sort)" \
		"::add-mask::ghs_secret_eleven"$'\n'"::add-mask::ghs_secret_thirteen" "masked tokens"
	local log jwt
	log=$(grep -v '^::add-mask::' <<< "$output$errors")
	jwt=$(requests | awk -F '\t' 'NR == 1 { print $3 }')
	check_lacks "$log" ghs_secret "the log"
	check_lacks "$log" "$jwt" "the log"
	check_lacks "$log" hidden-owner "the log"
	check_lacks "$(< "$work/curl/arguments")" ghs_secret "curl's arguments"
	check_lacks "$(< "$work/curl/arguments")" "$jwt" "curl's arguments"

	rm -r "$work/curl"
	installations 1 11
	installation_token 11 ghs_secret_eleven
	repositories ghs_secret_eleven 1
	run_fan_out
	check_eq "$status" 0 "exit code outside GitHub Actions"
	check_lacks "$output$errors" ghs_secret "the log outside GitHub Actions"
}

prints_its_usage_and_refuses_wrong_arguments() {
	run_fan_out --help
	check_eq "$status" 0 "exit code of --help"
	check_contains "$output" "usage: fan-out.sh [-h | --help]" "usage"
	run_fan_out --unknown
	check_eq "$status" 2 "exit code of a wrong argument"
	check_contains "$errors" "usage: fan-out.sh" "usage on stderr"
	check_eq "$(requests)" '' "requests"
}

run_test starts_the_workflow_on_every_default_branch
run_test reads_a_second_page_of_installations_at_exactly_100
run_test reads_a_second_page_of_repositories_at_exactly_100
run_test leaves_out_suspended_installations_and_archived_or_disabled_repositories
run_test counts_404_and_422_as_not_set_up
run_test retries_a_transient_answer_and_then_starts
run_test renews_the_token_after_a_401
run_test renews_a_token_older_than_50_minutes
run_test warns_when_a_repository_stays_transient
run_test skips_an_installation_that_answers_404
run_test warns_when_an_installation_cannot_be_read
run_test counts_an_installation_that_stops_on_an_error_as_failed
run_test handles_installations_at_the_same_time
run_test handles_one_installation_at_a_time_when_configured
run_test refuses_a_wrong_number_of_parallel_installations
run_test fails_when_the_installations_cannot_be_listed
run_test signs_a_jwt_with_the_client_id
run_test prints_no_token_and_no_repository_name
run_test prints_its_usage_and_refuses_wrong_arguments
finish
