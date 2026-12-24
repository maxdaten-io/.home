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
