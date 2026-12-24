-- Moments where the user may have corrected the agent. A shortlist to read, not
-- a verdict: `wording` in particular matches plain instructions too.
CREATE VIEW corrections AS
WITH ctx AS (
    SELECT *, own_text(text) AS said,
        last_value(CASE WHEN author = 'agent' THEN text END IGNORE NULLS) OVER before AS agent_said,
        max(CASE WHEN author = 'interrupt' THEN line_no END) OVER before AS interrupt_line,
        max(CASE WHEN author = 'human' THEN line_no END) OVER before AS previous_human_line
    FROM messages
    WINDOW before AS (PARTITION BY tool, source ORDER BY line_no
                      ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
), human AS (
    SELECT *,
        coalesce(interrupt_line > coalesce(previous_human_line, 0), false) AS after_interrupt,
        agent_said IS NOT NULL AND NOT regexp_matches(said, '(?i)^\W*no (problem|worries)\b') AND (
            regexp_matches(said, '(?i)^\W*(no|nope|nein|nee|stop|stopp|wait|warte|halt|wrong|falsch|actually|moment|hmm+|doch)\b')
            OR regexp_matches(left(said, 600), '(?i)\b(i (meant|said|asked|told|already)|not what i|that''?s (not|wrong)|this is (not|wrong)|(please )?(don''?t|do not|never|stop) \w+|you (didn''?t|did not|forgot|missed|should(n''?t)?( not)? have|ignored|broke|keep)|why (did|do|are|didn''?t) you|revert|undo|roll ?back|still (not|broken|wrong|see|\w+ing)|(doesn''?t|does not|didn''?t) work|not working|unnecessary|too (much|long|complicated|verbose))\b')
            OR regexp_matches(left(said, 600), '(?i)\b(ich (meinte|sagte|wollte)|habe ich (gesagt|gemeint)|nicht so|stimmt nicht|(bitte )?nicht mehr|warum (hast|machst) du|du (hast|solltest|sollst)|rückgängig|immer noch|schon wieder|vergessen|funktioniert nicht|geht nicht|zu (lang|viel|kompliziert))\b')
        ) AS by_wording
    FROM ctx WHERE author = 'human' AND NOT is_copy
), found AS (
    SELECT tool, source, line_no, ts,
        concat_ws(', ', CASE WHEN after_interrupt THEN 'interrupted' END,
            CASE WHEN by_wording THEN 'wording' END) AS signals, said, agent_said
    FROM human WHERE after_interrupt OR by_wording
    UNION ALL
    SELECT t.tool, t.source, t.result_line, t.ts, 'rejected', t.result,
        concat(t.name, ' ', left(t.input, 1000))
    FROM tool_calls t
    WHERE t.decision = 'reject' AND t.decision_source LIKE 'user%' AND NOT t.is_copy
)
SELECT f.tool, s.project, f.ts, f.signals, right(mask(f.agent_said), 1500) AS agent_did,
    left(mask(f.said), 2000) AS user_said, s.session_id, s.path, f.line_no
FROM found f JOIN sessions s USING (tool, source)
WHERE NOT s.is_subagent;

-- What keeps failing, one row per cause. Rank by sessions: a cause seen in many
-- sessions is the environment's fault. `expected` marks ordinary outcomes such
-- as a red test or a search without a match.
CREATE VIEW tool_failures AS
WITH failures AS (
    SELECT t.*, s.project, s.root_session, s.path,
        coalesce(regexp_replace(error, '\s+', ' ', 'g'), '') AS message
    FROM tool_calls t JOIN sessions s USING (tool, source)
    WHERE error_type IS NOT NULL AND NOT is_copy
), caused AS (
    SELECT *, CASE
            WHEN error_type = 'missing command' THEN coalesce(nullif(regexp_extract(message, 'command not found: ([\w.+-]+)', 1), ''),
                nullif(regexp_extract(message, '([\w.+-]+): (?:command )?not found', 1), ''), program, name)
            WHEN error_type LIKE 'denied%' OR (command IS NULL AND error_type = 'other')
                THEN name || ': ' || left(regexp_replace(message, '"[^"]*"|/\S+|\d+', '…', 'g'), 70)
            ELSE coalesce(program, name)
        END AS cause
    FROM failures
)
SELECT error_type, cause, error_type IN ('check failed', 'no match', 'interrupted', 'silent exit') AS expected,
    count(DISTINCT root_session) AS sessions, count(*) AS failures,
    list(DISTINCT tool ORDER BY tool) AS tools, list(DISTINCT project ORDER BY project) AS projects,
    max(ts) AS last_seen, left(arg_max(message, ts), 300) AS example,
    arg_max(path, ts) AS path, arg_max(line_no, ts) AS line_no
FROM caused GROUP BY ALL;

-- A failure and what the agent did about it within its next 12 calls. Two calls
-- belong together when they share enough words; a guess, so read before judging.
CREATE VIEW workarounds AS
WITH calls AS (
    SELECT *, row_number() OVER (PARTITION BY tool, source ORDER BY line_no, call_id) AS seq,
        coalesce(command, input) AS body, coalesce(program, name) AS what
    FROM tool_calls WHERE NOT is_copy AND name NOT IN ('write_stdin', 'wait', 'TaskOutput', 'Monitor')
), words AS (
    SELECT *, -- Whole paths count as one word, so a shared folder alone relates nothing.
        list_distinct(regexp_extract_all(lower(left(coalesce(core_of(command), input), 1500)), '[a-z0-9_./~-]{4,}')) AS bag FROM calls
), failed AS (
    SELECT * FROM words WHERE is_error AND error_type NOT IN ('check failed', 'no match', 'interrupted', 'silent exit')
), related AS (
    SELECT f.tool, f.source, f.seq, n.seq AS next_seq, n.is_error AS next_error, n.what AS next_what,
        n.body AS next_body, n.ts AS next_ts, n.what = f.what AS same_program
    FROM failed f JOIN words n ON n.tool = f.tool AND n.source = f.source AND n.seq BETWEEN f.seq + 1 AND f.seq + 12
    WHERE len(list_intersect(f.bag, n.bag)) >= greatest(least(2, len(f.bag)), 0.5 * least(len(f.bag), len(n.bag)))
), starts AS (
    -- Only the first failure of a chain; later ones are its attempts.
    SELECT * FROM failed f WHERE NOT EXISTS (
        SELECT 1 FROM related r WHERE r.tool = f.tool AND r.source = f.source AND r.next_seq = f.seq)
), solved AS (
    SELECT tool, source, seq, min(next_seq) FILTER (NOT next_error) AS ok_seq FROM related GROUP BY ALL
)
SELECT f.tool, s.project, f.ts, f.error_type, f.what AS failed_with,
    CASE WHEN v.ok_seq IS NULL THEN 'dropped' WHEN r.same_program THEN 'changed the call' ELSE 'switched tool' END AS outcome,
    r.next_what AS worked_with,
    1 + (SELECT count(*) FROM related x WHERE x.tool = f.tool AND x.source = f.source AND x.seq = f.seq
         AND x.next_error AND x.next_seq < coalesce(v.ok_seq, 1e9)) AS failed_attempts,
    round(epoch(r.next_ts - f.ts) / 60, 1) AS minutes,
    left(f.body, 400) AS failed_call, f.error, left(r.next_body, 400) AS working_call,
    s.root_session, s.path, f.line_no
FROM starts f JOIN sessions s USING (tool, source)
LEFT JOIN solved v ON v.tool = f.tool AND v.source = f.source AND v.seq = f.seq
LEFT JOIN related r ON r.tool = f.tool AND r.source = f.source AND r.seq = f.seq AND r.next_seq = v.ok_seq;

-- Where output and time go. Tokens are estimated at 4 characters each and count
-- only the first read, though output stays in context afterwards. `repeats` are
-- calls whose input and output both match an earlier call in the same session.
-- Minutes include waiting for approval, but not questions put to the user.
CREATE VIEW expensive_calls AS
WITH calls AS (
    SELECT t.* REPLACE (CASE WHEN name NOT IN ('request_user_input', 'AskUserQuestion', 'ExitPlanMode')
            THEN duration_s END AS duration_s),
        s.project, s.root_session, s.path, row_number() OVER (
            PARTITION BY t.tool, t.source, name, input_hash, result_hash ORDER BY t.line_no) > 1 AND result_chars > 0 AS is_repeat
    FROM tool_calls t JOIN sessions s USING (tool, source) WHERE NOT is_copy
)
SELECT tool, project, name, program, count(DISTINCT root_session) AS sessions, count(*) AS calls,
    round(sum(result_chars) / 4000)::INT AS total_ktokens, round(avg(result_chars) / 4000, 1) AS avg_ktokens,
    round(max(result_chars) / 4000, 1) AS max_ktokens,
    count(*) FILTER (is_repeat) AS repeats,
    round(coalesce(sum(result_chars) FILTER (is_repeat), 0) / 4000)::INT AS repeat_ktokens,
    round(sum(duration_s) / 60)::INT AS total_minutes, round(max(duration_s) / 60, 1) AS max_minutes,
    left(arg_max(coalesce(command, input), result_chars), 300) AS biggest_call,
    arg_max(path, result_chars) AS path, arg_max(line_no, result_chars) AS line_no
FROM calls GROUP BY ALL;
