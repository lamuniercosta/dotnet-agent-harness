# quick-allow.sh -- sourced by the Claude hook command (adapters/claude/settings.json).
# Answers plainly harmless payloads in the shell that is already open and hands
# everything else to the PowerShell hook. Sourced, never executed.
# The lines up to esac are plain POSIX sh on purpose: dash and bash 3.2 cannot
# parse the bash 4 body below (dash stops on process substitution, and its exit
# code 2 means "block"), so they return here with stdin untouched and the pwsh
# hook that follows in the command runs as before. A shell reads a sourced file
# line by line, so the body is never parsed there. If this file is missing, cut
# off, or has CRLF endings the shell reports it and the pwsh hook still runs.
case "${BASH_VERSION:-}" in
    4.*|5.*|6.*|7.*|8.*|9.*) ;;
    *) return 0 ;;
esac
# Only bash 4+ reaches here. If this file itself has CRLF endings, the body
# below would be parsed with stray CRs, so hand back to the pwsh hook instead.
[ -r "${BASH_SOURCE[0]}" ] || return 0
_qa_found_cr=0
while IFS= read -r _qa_line || [ -n "$_qa_line" ]; do
    case "$_qa_line" in
        *$'\r') _qa_found_cr=1; break ;;
    esac
done < "${BASH_SOURCE[0]}"
if [ "$_qa_found_cr" -ne 0 ]; then return 0; fi
unset _qa_found_cr _qa_line
_quick_allow_main() {
    LC_ALL=C
    local allow=0 expected_sha="" expected_sha_crlf="" payload="" hook_file actual_sha low tn_rest head after s re_esc re_rm rc jstr jnum jprim jkv jobj jval jhead
    case "$HOOK" in
        guard) expected_sha="0b260434b67c1cc412d01733b71cad301fa89577b09161114a1c8b749ee7868b"; expected_sha_crlf="53e707d2220cd463001f4516cc31ecb3711ca44337ee8c2a25c990016819f9bb" ;;
        format-on-edit) expected_sha="b82630da35436d6efcc7625f9820350966c583ff9d26dd7e9a102ee33576eb27"; expected_sha_crlf="f6952033c854e00fce0c2723440f105ad865f6ccf517290de24fa1c869762baa" ;;
        gate-nudge) expected_sha="016d42ed885929c6ab807839bdd3ce5d7cda5fd599242e219954d50fea23fc18"; expected_sha_crlf="dc17a1a2029b21101674802f4c75a2cd179bfee9dd83ad45181ee71723eeded1" ;;
        *) expected_sha=""; expected_sha_crlf="" ;;
    esac
    if ! payload=$(cat); then
        if [ -z "$payload" ]; then
            return 1
        fi
        if [ "$HOOK" = "guard" ]; then
            printf '%s\n' "guard: BLOCKED - could not read the whole request, try again" >&2
            exit 2
        fi
        exit 0
    fi
    hook_file="$CLAUDE_PROJECT_DIR/scripts/hooks/$HOOK.ps1"
    actual_sha=""
    if [ "${#payload}" -le 16384 ]; then
        low=${payload,,}
        if [[ $payload != *[![:print:]]* ]]; then
            re_esc='(^|[^\\])(\\\\)*\\[^"\\/nrt]'
            [[ $low =~ $re_esc ]]; rc=$?
            if [ "$rc" -eq 1 ]; then
                case "$HOOK" in
                    guard)
                        if [[ $low == *tool_name* ]]; then
                            tn_rest=${low#*tool_name}
                            if [[ $tn_rest != *tool_name* ]] && [[ $low == *'"tool_name"'* ]]; then
                                head=${low%%'"tool_name"'*}
                                if [ "${#head}" -le 4096 ]; then
                                    jstr='"([^"\\]|\\.)*"'
                                    jnum='-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?'
                                    jprim="($jstr|$jnum|true|false|null)"
                                    jkv="$jstr:$jprim"
                                    jobj="\\{($jkv(,$jkv)*)?\\}"
                                    jval="($jprim|$jobj)"
                                    jhead="^\\{($jstr:$jval,)*$"
                                    [[ $head =~ $jhead ]]; rc=$?
                                    if [ "$rc" -eq 0 ]; then
                                        after=${low#*'"tool_name"'}
                                        if [[ $after == ':"bash","tool_input":{'* ]]; then
                                            re_rm='rm[^a-z0-9_]'
                                            [[ $low =~ $re_rm ]]; rc=$?
                                            if [ "$rc" -eq 1 ]; then
                                                s=${low//\\/}
                                                s=${s//\"/}
                                                s=${s//\'/}
                                                if [[ $s != *push* && $s != *reset* && $s != *checkout* && $s != *restore* ]]; then
                                                    allow=1
                                                fi
                                            fi
                                        fi
                                    fi
                                fi
                            fi
                        fi
                        ;;
                    format-on-edit|gate-nudge)
                        if [[ $low != *.cs* ]]; then
                            allow=1
                        fi
                        ;;
                esac
            fi
        fi
    fi
    if [ "$allow" = "1" ]; then
        actual_sha=""
        if ! { [ -n "$expected_sha" ] && read -r actual_sha _ < <(sha256sum < "$hook_file" 2>/dev/null) && { [ "$actual_sha" = "$expected_sha" ] || [ "$actual_sha" = "$expected_sha_crlf" ]; }; }; then
            allow=0
        fi
    fi
    if [ "$allow" = "1" ]; then
        exit 0
    fi
    printf %s "$payload" | pwsh -NoProfile -ExecutionPolicy Bypass -File "$CLAUDE_PROJECT_DIR/scripts/hooks/$HOOK.ps1"
    exit $?
}
_quick_allow_main
