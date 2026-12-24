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

-- Codex wraps comments on its answer in boilerplate; keep the comments.
CREATE MACRO said_of(t) AS CASE WHEN t LIKE '%# Response annotations:%'
    THEN trim(concat(array_to_string(regexp_extract_all(t, '"annotation":"((?:[^"\\]|\\.)*)"', 1), chr(10)), chr(10),
        regexp_extract(t, '(?s)## My request:?\s*(.*)$', 1)), chr(10) || ' ')
    ELSE own_text(t) END;

-- Mask before cutting: a cut can split a token so that it no longer matches.
CREATE MACRO mask(t) AS regexp_replace(regexp_replace(regexp_replace(t,
    '(?s)(-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)|^[A-Za-z0-9+/=\s]*-----END [A-Z ]*PRIVATE KEY-----)', '[masked]', 'g'),
    '(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,}|xox[a-z]-[A-Za-z0-9-]{10,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|ya29\.[A-Za-z0-9_.-]{20,}|AGE-SECRET-KEY-[A-Z0-9]+|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(\.[A-Za-z0-9_-]*)?)', '[masked]', 'g'),
    '(?i)((?:password|passwd|secret|token|api[_-]?key)["'']?\s*[:=]\s*["'']?|bearer\s+)[^\s"'',;]{8,}', '\1[masked]', 'g');

-- First n characters, masked. The margin keeps a token split at its end out of view.
CREATE MACRO excerpt(t, n) AS left(mask(left(t, n + 8000)), n);

-- Codex puts a run id and timing before the output; both differ on every call.
CREATE MACRO output_of(r) AS regexp_replace(r, '(?s)^(?:Chunk ID|Wall time|Script completed|Script failed|Exit code).{0,300}?Output:\n', '');

-- The shell command of a call, whichever tool ran it; NULL for other tools.
CREATE MACRO command_of(name, input) AS CASE
    WHEN name = 'Bash' THEN s(try_cast(input AS JSON), '$.command')
    WHEN name = 'exec_command' THEN s(try_cast(input AS JSON), '$.cmd')
    WHEN name IN ('shell', 'shell_command') THEN regexp_replace(coalesce(
        array_to_string(json_extract_string(try_cast(input AS JSON), '$.command[*]'), ' '),
        s(try_cast(input AS JSON), '$.command')), '^\S*(bash|zsh|fish|sh) -l?c ', '')
    -- exec runs JavaScript: take the command from {cmd: "..."} or from helper(`...`).
    WHEN name = 'exec' THEN coalesce(
        nullif(regexp_extract(input, '\bcmd["'']?\s*:\s*["''`]((?:[^"''`\\]|\\.)*)', 1), ''),
        nullif(regexp_extract(input, '\)\(\s*(?:`([^`]*)|''[^'']*''|"[^"]*")', 1), ''),
        nullif(regexp_extract(input, '\)\(\s*["'']([^"'']*)', 1), ''))
END;

-- A command without its leading cd, assignments and wrappers.
CREATE MACRO core_of(command) AS regexp_replace(command,
    '^\s*(?:#[^\n]*\n\s*|(?:cd|export|set|source|unset|mkdir|sleep|echo)\b[^;&\n]*(?:&&|;|\n)\s*|[A-Za-z_]\w*=(?:"[^"]*"|''[^'']*''|\$\([^)]*\)|[^\s;&]*)\s*(?:;|&&|\n)?\s*|(?:sudo|time|env|command|timeout\s+\S+|\S*scripts/in\s+\S+)\s+|[({]\s*)*', '');

-- First program of a command. A label for grouping: in a long script the part
-- that failed may be a later one.
CREATE MACRO program_of(command) AS nullif(regexp_extract(core_of(command), '^(?:[^\s;|&()]*/)?([\w.+-]+)', 1), '');

-- The line that says what went wrong: the last one that reads like an error.
-- Other output, such as source code, must not decide the error type.
CREATE MACRO error_line_of(r) AS trim(list_last(list_filter(
    string_split(concat(left(r, 3000), chr(10), right(r, 3000)), chr(10)),
    lambda l: length(l) < 1000 AND regexp_matches(l,
        '^\w*(Error|Exception)\b|(?i)^\W*(\S+ ){0,3}\S*\b(error|fatal|usage|exception|panicked|traceback)\b\S*[: ]|^[^\s:][^:]{0,120}: .{0,200}(not found|no such|denied|invalid|unknown|unexpected|cannot|can''t|could not|unable|refused|timed out|unrecognized|does not|not permitted|failed|parse error|syntax error|unbound|illegal|not a )|^\W*(command not found|failed to|could not|cannot|unable to|no such|permission|timed out|terminated|unauthori[sz]ed)|: command not found'))));

CREATE MACRO error_type_of(outcome, decision_source, program, command, exit_code, r) AS CASE  -- r: the error line, or the message of a non-shell tool
    WHEN outcome = 'denied' THEN 'denied by ' || CASE WHEN decision_source = 'hook' THEN 'hook'
        WHEN decision_source LIKE 'user%' THEN 'user' ELSE 'policy' END
    WHEN regexp_matches(r, 'hook error:') THEN 'denied by hook'
    WHEN regexp_matches(r, 'is isolated in the worktree') THEN 'denied by isolation'
    WHEN regexp_matches(r, '(?i)a message for you came first|user doesn''t want') THEN 'interrupted'
    WHEN regexp_matches(r, '(?i)has not been read yet|modified since|to replace (was )?not found|found \d+ matches of the string|apply_patch verification failed|failed to find expected lines') THEN 'edit mismatch'
    WHEN regexp_matches(r, '(?i)command not found|: not found\b.*\bsh\b|unknown command: ') THEN 'missing command'
    WHEN exit_code = 1 AND program IN ('grep', 'rg', 'diff', 'cmp', 'test', '[', 'pgrep', 'which', 'fd') THEN 'no match'
    WHEN regexp_matches(command, '(?i)\b(cargo|go|npm|pnpm|yarn|bun|just|make|stack|cabal|gradlew?|devenv|nix|terraform|pytest|bats)\b[^;|&\n]*\b(test|tests|check|lint|clippy|build|validate|typecheck|bats)\b|\b(pytest|treefmt|shellcheck|tsc|eslint)\b') THEN 'check failed'
    WHEN regexp_matches(r, 'No module named|Cannot find (module|package) ') THEN 'missing module'
    WHEN regexp_matches(r, '(?i)unauthori[sz]ed|\b40[13]\b|not logged in|sign in|authentication (failed|required)|invalid credentials|permission.?denied|operation not permitted') THEN 'no access'
    WHEN exit_code IN (124, 137, 143) OR regexp_matches(r, '(?i)timed? ?out') THEN 'timeout'
    WHEN regexp_matches(r, '(?i)could not resolve host|connection refused|network is unreachable|failed to connect') THEN 'network'
    WHEN regexp_matches(r, '(?i)unknown (option|flag|argument|shorthand|subcommand)|unrecognized (option|argument|subcommand)|(invalid|unexpected|illegal) (option|argument)|unexpected token|syntax error|parse error|^usage:') THEN 'wrong usage'
    WHEN regexp_matches(r, '(?i)no such file|does not exist|cannot find|not found') THEN 'not found'
    WHEN r IS NULL OR r = '' THEN 'silent exit'
    ELSE 'other'
END;
