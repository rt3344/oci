#!/usr/bin/env bash
# R4013: single source for shell-side redaction rules used on public CI logs
# (run-opencode.sh), watch.log (egress-watch.sh) and Telegram notices
# (tg-notify.sh).
#
# Pure stdin->stdout helpers only: no shell options, no I/O, no global state.
# Two layers keep each caller's original scope without copying sed rules:
#   redact_secret_shapes  six third-party credential/bot-token rules shared by
#                         all three surfaces (R3032/R2999, aligned with the
#                         bridge's redactSecrets()).
#   redact_log_shapes     full public-log rules: the six legacy log rules
#                         (Telegram URL/bare tokens, Bearer, ses_/msg_ id
#                         shortening) followed by the six shared rules. Extra
#                         sed -E expressions passed by the caller run before
#                         both (run-opencode prepends its body-field mask).
#
# Callers keep their own surface-specific pieces:
#   - run-opencode.sh redact(): masks message body fields first, then calls
#     redact_log_shapes.
#   - egress-watch.sh redact_watch(): delegates to redact_log_shapes.
#   - tg-notify.sh redact_notify_text(): replaces the exact bot token first,
#     then calls redact_secret_shapes (no session/message id shortening).

# Internal: one sed process applies caller prefix rules, then the six shared
# token-shape rules. Kept private so the six patterns are defined exactly once.
_redact_sed() {
  sed -E "$@" \
    -e 's#/bot[0-9]{5,}:[A-Za-z0-9_-]{8,}#/bot<redacted>#g' \
    -e 's/\bbot[0-9]{5,}:[A-Za-z0-9_-]{8,}\b/bot<redacted>/g' \
    -e 's/[0-9]{6,12}:[A-Za-z0-9_-]{30,}/<telegram-token>/g' \
    -e 's/sk-[A-Za-z0-9_-]{12,}/<api-token>/g' \
    -e 's/\b(Bearer)[[:space:]]+[A-Za-z0-9._~+/-]{12,}=*/\1 <bearer-token>/g' \
    -e 's/([?&](api_key|apikey|access_token|token|key)=)[^&[:space:]"\x27<>]{6,}/\1<token>/gI'
}

# Six token-shape rules shared by public logs and Telegram notices.
redact_secret_shapes() {
  _redact_sed
}

# Full public-log rules: optional caller prefix rules, the six legacy log
# rules, then the six shared token-shape rules in the same sed pass.
redact_log_shapes() {
  _redact_sed "$@" \
    -e 's#(/bot)[0-9]{8,10}:[A-Za-z0-9_-]{30,}#\1<telegram-token>#g' \
    -e 's/(^|[^0-9A-Za-z_])[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1<telegram-token>/g' \
    -e 's/(^|[^0-9A-Za-z_])bot[0-9]{8,10}:[A-Za-z0-9_-]{30,}/\1bot<telegram-token>/g' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._-]+/\1<redacted>/g' \
    -e 's/(ses_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1…/g' \
    -e 's/(msg_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+/\1…/g'
}
