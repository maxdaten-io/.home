-- `->>` binds looser than `=` in DuckDB, so every access goes through s().
CREATE MACRO s(j, p) AS json_extract_string(j, p);

-- Text of a content field that is a string or a list of blocks.
CREATE MACRO content_text(c) AS CASE json_type(c)
    WHEN 'VARCHAR' THEN json_extract_string(c, '$')
    WHEN 'ARRAY' THEN array_to_string(json_extract_string(c, '$[*].text'), chr(10))
END;

-- Text the harness or another agent wrote under the "user" role. Orca marks its
-- own messages with the same metadata as typed ones, so only the text tells.
CREATE MACRO is_injected(t) AS regexp_matches(t, '^\s*(<(task-notification|command-name|command-message|local-command|system-reminder|artifact-content|bash-|environment_context|recommended_plugins|user_instructions|turn_aborted|send_user_message_question_reply)|\[(Orca|Your SOUL\.md|The skills from)|──── From|This session is being continued|You are working inside Orca|Name this chat from|# AGENTS\.md|The following is the Codex agent history)');

-- What the user wrote themselves: no viewer context, quotes, image markers,
-- attached page dumps or plans pasted back for implementation.
CREATE MACRO own_text(t) AS trim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(t,
    '(?s)<artifact-view-context[^>]*/>|<artifact-view-context.*?</artifact-view-context>', '', 'g'),
    '(?s)<!--.*?-->|<image>|\[Image #\d+\]', '', 'g'),
    '(?s)(PLEASE IMPLEMENT THIS PLAN:|Attached browser context from ).*$', ''),
    '(?m)^\s*>.*$', '', 'g'), chr(10) || ' ');

-- Mask before cutting: a cut can split a token so that it no longer matches.
CREATE MACRO mask(t) AS regexp_replace(regexp_replace(regexp_replace(t,
    '(?s)(-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)|^[A-Za-z0-9+/=\s]*-----END [A-Z ]*PRIVATE KEY-----)', '[masked]', 'g'),
    '(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,}|xox[a-z]-[A-Za-z0-9-]{10,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|ya29\.[A-Za-z0-9_.-]{20,}|AGE-SECRET-KEY-[A-Z0-9]+|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(\.[A-Za-z0-9_-]*)?)', '[masked]', 'g'),
    '(?i)((?:password|passwd|secret|token|api[_-]?key)["'']?\s*[:=]\s*["'']?|bearer\s+)[^\s"'',;]{8,}', '\1[masked]', 'g');

-- First n characters, masked. The margin keeps a token split at its end out of view.
CREATE MACRO excerpt(t, n) AS left(mask(left(t, n + 8000)), n);
