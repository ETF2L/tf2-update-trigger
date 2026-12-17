# shellcheck shell=bash
# Copyright 2026 ETF2L Contributors, davenonymous
#
# The checks and the stub curl of the tests of the scripts, plain bash. A test
# file defines test functions and ends with
#
#   run_test the_first_test
#   run_test the_second_test
#   finish
#
# Each test runs in a subshell of its own, in a new temporary directory
# ($work, also the current directory) that is removed afterwards; its first
# failed check prints the test's name and what failed, and ends it. finish
# exits non-zero when a test failed.
#
# install_curl_stub puts a curl first on PATH that answers from a queue of
# canned answers per request (see reply) and records every request. It needs
# no network: a request without an answer is recorded as unexpected and fails
# the test at the next check_requests_expected.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# For the test files that source this one.
# shellcheck disable=SC2034
readonly REPO_DIR GITHUB_API=https://api.github.com

failed_tests=0
current_test=''

check_failed() {
	echo "$current_test: $*" >&2
	exit 1
}

check_eq() {
	local actual=$1 expected=$2 what=$3
	[[ $actual == "$expected" ]] || check_failed "$what: got"$'\n'"$actual"$'\n'"expected"$'\n'"$expected"
}

check_contains() {
	local text=$1 part=$2 what=$3
	[[ $text == *"$part"* ]] || check_failed "$what: \"$part\" is not in"$'\n'"$text"
}

check_lacks() {
	local text=$1 part=$2 what=$3
	[[ $text != *"$part"* ]] || check_failed "$what: \"$part\" is in"$'\n'"$text"
}

run_test() {
	current_test=$1
	local status
	work=$(mktemp -d)
	# Not as part of an || list, which would turn errexit off in the test.
	set +e
	(
		set -e
		trap 'rm -rf "$work"' EXIT
		cd "$work"
		"$current_test"
	)
	status=$?
	set -e
	if ((status != 0)); then
		failed_tests=$((failed_tests + 1))
		echo "FAILED $current_test" >&2
	else
		echo "ok     $current_test"
	fi
}

finish() {
	if ((failed_tests > 0)); then
		echo "$failed_tests test(s) failed" >&2
		exit 1
	fi
}

# run_script SCRIPT [ARGUMENT...]
# Runs the script with $work/bin first on PATH. Its stdout is in $output, its
# stderr in $errors, its exit code in $status, for the test files.
# shellcheck disable=SC2034
run_script() {
	status=0
	PATH="$work/bin:$PATH" "$@" > "$work/stdout" 2> "$work/stderr" || status=$?
	output=$(< "$work/stdout")
	errors=$(< "$work/stderr")
}

# Puts the stub curl into $work/bin. It keeps its state in $work/curl:
#   answers/KEY/N.status, N.headers, N.body, N.advance  the queue (see reply)
#   requests    one line per request: METHOD, URL, the bearer token and the
#               body, separated by tabs
#   arguments   the arguments of every call, one call per line
#   headers     the headers of every request, read from the files curl got
#               them in, as "METHOD URL: HEADER"
#   unexpected  requests and options the stub has no answer for
# It understands the options the scripts use (-X, -H, -w, --data-binary,
# --connect-timeout, --max-time, --fail-with-body, -f, -s, -S, -L) and fills
# %{http_code}, %{exitcode} and %header{NAME} of -w. A call without both
# --connect-timeout and --max-time is unexpected. Status 000 stands for no
# answer: curl's exit code 28, a timeout. With -f or --fail-with-body a status
# of 400 or more exits 22, -f without the body.
install_curl_stub() {
	mkdir -p "$work/bin" "$work/curl/answers"
	cat > "$work/bin/curl" <<- 'STUB'
		#!/usr/bin/env bash
		set -euo pipefail
		state=${0%/bin/curl}/curl
		printf '%s\n' "$*" >> "$state/arguments"

		unexpected() {
			printf '%s\n' "$*" >> "$state/unexpected"
			exit 2
		}

		method='' url='' format='' data='' fail=none show_errors=false headers=() time_limits=0
		while (($# > 0)); do
			case $1 in
				-X) method=$2; shift 2 ;;
				-H)
					if [[ $2 == @* ]]; then
						mapfile -t -O "${#headers[@]}" headers < "${2#@}"
					else
						headers+=("$2")
					fi
					shift 2
					;;
				-w) format=$2; shift 2 ;;
				--data-binary) data=$2; shift 2 ;;
				--connect-timeout | --max-time)
					time_limits=$((time_limits + 1))
					shift 2
					;;
				--fail-with-body) fail=with-body; shift ;;
				--*) unexpected "option $1" ;;
				-?*)
					flags=${1#-}
					while [ -n "$flags" ]; do
						case ${flags:0:1} in
							f) fail=silent ;;
							S) show_errors=true ;;
							s | L) ;;
							*) unexpected "option -${flags:0:1}" ;;
						esac
						flags=${flags:1}
					done
					shift
					;;
				*)
					[ -z "$url" ] || unexpected "a second URL $1"
					url=$1
					shift
					;;
			esac
		done
		[ "$time_limits" = 2 ] || unexpected "a request without --connect-timeout and --max-time"
		if [ -z "$method" ]; then
			method=GET
			[ -z "$data" ] || method=POST
		fi

		token=''
		for header in "${headers[@]}"; do
			printf '%s %s: %s\n' "$method" "$url" "$header" >> "$state/headers"
			if [[ $header == 'Authorization: Bearer '* ]]; then
				token=${header#Authorization: Bearer }
			fi
		done
		printf '%s\t%s\t%s\t%s\n' "$method" "$url" "$token" "$data" >> "$state/requests"

		key() {
			printf '%s' "$*" | sha1sum | cut -c1-40
		}
		queue=$state/answers/$(key "$method $url $token")
		[ -d "$queue" ] || queue=$state/answers/$(key "$method $url")
		[ -d "$queue" ] || {
			printf '%s %s\n' "$method" "$url" >> "$state/unexpected"
			exit 7
		}
		served=$(cat "$queue/served" 2> /dev/null || echo 0)
		echo $((served + 1)) > "$queue/served"
		answer=$((served + 1))
		[ -f "$queue/$answer.status" ] || answer=$(find "$queue" -name '*.status' | wc -l)
		status=$(< "$queue/$answer.status")
		if [ -f "$queue/$answer.wait" ]; then
			read -r limit awaited < "$queue/$answer.wait"
			for ((tenth = 0; ; tenth++)); do
				if awk -F '\t' -v url="$awaited" '$2 == url { found = 1 } END { exit !found }' "$state/requests"; then
					break
				fi
				if ((tenth >= limit * 10)); then
					status=000
					break
				fi
				sleep 0.1
			done
		fi
		if [ -f "$queue/$answer.advance" ]; then
			echo $(($(< "${state%/curl}/clock") + $(< "$queue/$answer.advance"))) > "${state%/curl}/clock"
		fi

		exit_code=0
		if [ "$status" = 000 ]; then
			exit_code=28
			[ "$show_errors" = false ] || echo "curl: (28) Operation timed out" >&2
		elif ((10#$status >= 400)) && [ "$fail" != none ]; then
			exit_code=22
			[ "$show_errors" = false ] || echo "curl: (22) The requested URL returned error: $status" >&2
		fi
		if [ "$status" != 000 ] && [ "$fail$exit_code" != silent22 ]; then
			cat "$queue/$answer.body"
		fi

		if [ -n "$format" ]; then
			written=${format//'\n'/$'\n'}
			written=${written//'%{http_code}'/$status}
			written=${written//'%{exitcode}'/$exit_code}
			while [[ $written =~ %header\{([^}]*)\} ]]; do
				name=${BASH_REMATCH[1]}
				value=$(awk -v name="$name" -F ': ' 'tolower($1) == tolower(name) { print $2; exit }' \
					"$queue/$answer.headers")
				written=${written//"%header{$name}"/$value}
			done
			printf '%s' "$written"
		fi
		exit "$exit_code"
	STUB
	chmod +x "$work/bin/curl"
}

# reply [-t TOKEN] [-H 'NAME: VALUE']... [-a SECONDS] [-w URL [-l SECONDS]]
#       METHOD URL STATUS [BODY]
# Queues an answer of the stub curl to the request: the status (000 for no
# answer), the headers and the body. Requests get the answers in the order they
# were queued, and the last one again when the queue is used up. With -t the
# answer is only for requests with that bearer token; those take precedence
# over answers for any token. With -a the stub's clock ($work/clock, see
# install_date_stub) moves on by SECONDS when it gives the answer. With -w the
# answer waits until a request to that URL arrived, at most -l SECONDS (10 by
# default), and is no answer (000) when none did.
reply() {
	local token='' advance='' awaited='' limit=10 headers=() option
	OPTIND=1
	while getopts t:H:a:w:l: option; do
		case $option in
			t) token=$OPTARG ;;
			H) headers+=("$OPTARG") ;;
			a) advance=$OPTARG ;;
			w) awaited=$OPTARG ;;
			l) limit=$OPTARG ;;
			*) check_failed "reply: unknown option" ;;
		esac
	done
	shift $((OPTIND - 1))
	local method=$1 url=$2 status=$3 body=${4:-}
	local key="$method $url" queue count
	[ -z "$token" ] || key="$key $token"
	queue=$work/curl/answers/$(printf '%s' "$key" | sha1sum | cut -c1-40)
	mkdir -p "$queue"
	count=$(find "$queue" -name '*.status' | wc -l)
	count=$((count + 1))
	echo "$status" > "$queue/$count.status"
	printf '%s' "$body" > "$queue/$count.body"
	if ((${#headers[@]} > 0)); then
		printf '%s\n' "${headers[@]}" > "$queue/$count.headers"
	else
		: > "$queue/$count.headers"
	fi
	[ -z "$advance" ] || echo "$advance" > "$queue/$count.advance"
	[ -z "$awaited" ] || echo "$limit $awaited" > "$queue/$count.wait"
}

# Fails the test when a script sent a request the stub had no answer for, or
# called curl with an option the stub does not know.
check_requests_expected() {
	[ ! -f "$work/curl/unexpected" ] || check_failed "unexpected requests:"$'\n'"$(< "$work/curl/unexpected")"
}

# The requests the stub curl received, one line each (see install_curl_stub).
requests() {
	cat "$work/curl/requests" 2> /dev/null || true
}

# Puts a date into $work/bin that prints the time in $work/clock, which starts
# at SECONDS, for "date +%s", and leaves every other call to the real date.
install_date_stub() {
	local seconds=$1 real_date
	real_date=$(command -v date)
	echo "$seconds" > "$work/clock"
	mkdir -p "$work/bin"
	cat > "$work/bin/date" <<- STUB
		#!/usr/bin/env bash
		if [ "\$*" = +%s ]; then
			cat "\${0%/bin/date}/clock"
		else
			exec "$real_date" "\$@"
		fi
	STUB
	chmod +x "$work/bin/date"
}
