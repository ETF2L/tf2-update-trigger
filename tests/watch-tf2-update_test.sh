#!/usr/bin/env bash
# Copyright 2026 ETF2L Contributors, davenonymous
#
# Tests of watch-tf2-update.sh, with the stub curl of lib.sh answering for
# Steam and GitHub, and a stub logger for --syslog.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly WATCH=$REPO_DIR/watch-tf2-update.sh
readonly STEAM_URL='https://api.steampowered.com/ISteamApps/UpToDateCheck/v1/?appid=440&version=0'
readonly DISPATCH_URL=$GITHUB_API/repos/etf2l/tf2-update-trigger/actions/workflows/fan-out.yml/dispatches
readonly TOKEN=github_pat_test_token
# What the script says when GitHub refuses to start TF2 11345175.
readonly NOT_STARTED='cannot start the Fan out workflow of etf2l/tf2-update-trigger on main for TF2 11345175'

# The answer of Steam with the version as required_version, as Steam gives it
# to a client that is out of date.
steam_reports() {
	local version=$1
	reply GET "$STEAM_URL" 200 "$(jq -cn --argjson version "$version" '{response: {success: true, up_to_date: false,
		version_is_listable: false, required_version: $version, message: "Your client is out of date"}}')"
}

# The state file, holding the version given.
announced() {
	mkdir -p "$work/state"
	echo "$1" > "$work/state/version"
}

# Runs the script with the state file $work/state/version, the token and the
# arguments given, and checks that it only sent requests it had answers for.
run_watch() {
	install_curl_stub
	GITHUB_TOKEN=$TOKEN run_script "$WATCH" --state "$work/state/version" "$@"
	check_requests_expected
}

# The bodies of the requests that started a Fan out workflow.
started_fan_outs() {
	requests | awk -F '\t' '$1 == "POST" { print $2 " " $4 }'
}

first_run_notes_the_version_and_starts_nothing() {
	steam_reports 11345174
	run_watch
	check_eq "$status" 0 "exit code"
	check_contains "$output" "No version known yet, noted TF2 11345174" "message"
	check_eq "$(< "$work/state/version")" 11345174 "state"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows"
}

reports_no_change() {
	announced 11345174
	steam_reports 11345174
	run_watch
	check_eq "$status" 0 "exit code"
	check_eq "$output" "No change, TF2 is at 11345174" "message"
	check_eq "$(< "$work/state/version")" 11345174 "state"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows"
}

starts_the_fan_out_for_a_newer_version() {
	# One digit longer, so that it is only newer as a number.
	announced 9999999
	steam_reports 10000000
	local dispatch=$GITHUB_API/repos/owner/name/actions/workflows/fan-out.yml/dispatches
	reply POST "$dispatch" 204
	run_watch --repo owner/name --ref develop
	check_eq "$status" 0 "exit code"
	check_eq "$output" "Started the Fan out workflow of owner/name on develop for TF2 10000000 (was 9999999)" \
		"message"
	check_eq "$(started_fan_outs)" "$dispatch {\"ref\":\"develop\",\"inputs\":{\"tf2_version\":\"10000000\"}}" \
		"started Fan out workflow"
	check_contains "$(< "$work/curl/headers")" "POST $dispatch: Authorization: Bearer $TOKEN" "token sent"
	check_eq "$(< "$work/state/version")" 10000000 "state"
	check_eq "$(find "$work/state" -type f -name 'version*' | sort)" "$work/state/version"$'\n'"$work/state/version.lock" \
		"files next to the state"
}

keeps_the_state_when_github_refuses() {
	announced 11345174
	steam_reports 11345175
	reply POST "$DISPATCH_URL" 401 \
		'{"message":"Bad credentials","documentation_url":"https://docs.github.com/rest","status":"401"}'
	run_watch
	check_eq "$status" 1 "exit code"
	check_contains "$errors" "$NOT_STARTED, GitHub answered: Bad credentials" "message"
	check_eq "$(< "$work/state/version")" 11345174 "state"
	check_eq "$(find "$work/state" -type f -name 'version*' | sort)" "$work/state/version"$'\n'"$work/state/version.lock" \
		"files next to the state"
}

starts_nothing_for_a_lower_version() {
	announced 11345175
	steam_reports 11345174
	run_watch
	check_eq "$status" 0 "exit code"
	check_contains "$output" "Steam reports an older version, TF2 11345174, than the 11345175 announced last" "message"
	check_eq "$(< "$work/state/version")" 11345175 "state"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows"
	# One digit shorter.
	announced 10000000
	steam_reports 9999999
	run_watch
	check_eq "$status" 0 "exit code for a shorter version"
	check_contains "$output" "Steam reports an older version, TF2 9999999, than the 10000000 announced last" \
		"message for a shorter version"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows for a shorter version"
}

fails_on_a_steam_answer_without_a_version() {
	announced 11345174
	reply GET "$STEAM_URL" 200 '{"response":{"success":false,"error":"Missing parameter"}}'
	run_watch
	check_eq "$status" 1 "exit code"
	check_contains "$errors" "reports no TF2 version" "message"
	check_eq "$(< "$work/state/version")" 11345174 "state"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows"
}

fails_on_a_state_that_holds_no_version() {
	announced 'not a version'
	steam_reports 11345175
	run_watch
	check_eq "$status" 1 "exit code"
	check_contains "$errors" "$work/state/version holds no TF2 version" "message"
	check_eq "$(started_fan_outs)" '' "started Fan out workflows"
}

leaves_the_check_to_a_run_that_holds_the_lock() {
	announced 11345174
	install_curl_stub
	# flock holds the lock while it runs the script, as a run still going would.
	GITHUB_TOKEN=$TOKEN run_script flock "$work/state/version.lock" "$WATCH" --state "$work/state/version"
	check_requests_expected
	check_eq "$status" 0 "exit code"
	check_eq "$output" "Another run still holds $work/state/version.lock, leaving the check to it" "message"
	check_eq "$(requests)" '' "requests"
	check_eq "$(< "$work/state/version")" 11345174 "state"
}

keeps_the_token_out_of_curls_arguments() {
	announced 11345174
	steam_reports 11345175
	reply POST "$DISPATCH_URL" 204
	run_watch
	check_eq "$status" 0 "exit code"
	check_contains "$(< "$work/curl/headers")" "Authorization: Bearer $TOKEN" "token sent"
	check_lacks "$(< "$work/curl/arguments")" "$TOKEN" "curl's arguments"
}

writes_to_syslog_with_its_tag() {
	announced 11345174
	steam_reports 11345175
	reply POST "$DISPATCH_URL" 403 '{"message":"Resource not accessible by personal access token"}'
	mkdir -p "$work/bin"
	# Appends "TAG PRIORITY LINE" for every line it reads, and "TAG PRIORITY
	# end" when its input ends.
	cat > "$work/bin/logger" <<- 'STUB'
		#!/usr/bin/env bash
		set -euo pipefail
		tag='' priority=user.notice
		while getopts t:p: option; do
			case $option in
				t) tag=$OPTARG ;;
				p) priority=$OPTARG ;;
				*) exit 2 ;;
			esac
		done
		while IFS= read -r line; do
			printf '%s %s %s\n' "$tag" "$priority" "$line" >> "${0%/bin/logger}/syslog"
		done
		printf '%s %s end\n' "$tag" "$priority" >> "${0%/bin/logger}/syslog"
	STUB
	chmod +x "$work/bin/logger"
	run_watch --syslog
	check_eq "$status" 1 "exit code"
	check_eq "$output$errors" '' "stdout and stderr"
	# The loggers run on their own and end after the script; wait for both, at
	# most ten seconds.
	local tries
	for ((tries = 0; tries < 100; tries++)); do
		[ "$(grep -c ' end$' "$work/syslog" 2> /dev/null)" != 2 ] || break
		sleep 0.1
	done
	local syslog message='Resource not accessible by personal access token'
	syslog=$(LC_ALL=C sort "$work/syslog" 2> /dev/null) || check_failed "nothing was written to syslog"
	check_eq "$syslog" "$(printf '%s\n' \
		'watch-tf2-update user.err curl: (22) The requested URL returned error: 403' \
		'watch-tf2-update user.err end' \
		"watch-tf2-update user.err watch-tf2-update.sh: $NOT_STARTED, GitHub answered: $message" \
		'watch-tf2-update user.notice end')" "syslog"
}

prints_its_usage_and_refuses_wrong_arguments() {
	run_watch --help
	check_eq "$status" 0 "exit code of --help"
	check_contains "$output" "usage: watch-tf2-update.sh --state FILE" "usage"
	run_watch --unknown
	check_eq "$status" 2 "exit code of a wrong argument"
	check_contains "$errors" "unknown argument --unknown" "message"
	check_eq "$(requests)" '' "requests"
}

run_test first_run_notes_the_version_and_starts_nothing
run_test reports_no_change
run_test starts_the_fan_out_for_a_newer_version
run_test keeps_the_state_when_github_refuses
run_test starts_nothing_for_a_lower_version
run_test fails_on_a_steam_answer_without_a_version
run_test fails_on_a_state_that_holds_no_version
run_test leaves_the_check_to_a_run_that_holds_the_lock
run_test keeps_the_token_out_of_curls_arguments
run_test writes_to_syslog_with_its_tag
run_test prints_its_usage_and_refuses_wrong_arguments
finish
