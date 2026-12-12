"""Offline CI decisions from synthetic snapshots, logs and runbooks."""


def cases():
    schema = " Write decision.json as one JSON object with exactly these fields (key order immaterial): "
    lists = " All arrays contain unique strings in ascending lexicographic order; use [] if empty."

    yield (
        "silent-workers",
        "The build board hasn't refreshed. Which jobs actually need a hung-worker intervention? "
        "Reconcile the snapshot with the controller journal using the on-call rules."
        + schema + "hung, cancelled, and wait, each an array of job names. Classify every job once."
        + lists,
        {
            "oncall.md": (
                "The board lists current attempts. A CANCELLED event for that attempt is final.\n"
                "A cancellation request alone changes no state. Wait on queued jobs.\n"
                "A running job is hung when it has gone more than 10 minutes\n"
                "without a worker heartbeat AND more than 10 minutes without step progress.\n"
                "Use the latest of board and journal for each signal. Other jobs wait.\n"
                "All times today UTC. Controller notices are neither signal.\n"
            ),
            "board.csv": (
                "job,attempt,state,heartbeat,progress\n"
                "bundle,2,running,12:13,12:10\n"
                "docs,1,running,12:11,12:12\n"
                "index,1,queued,-,-\n"
                "lint,1,running,12:14,12:06\n"
                "render,1,running,12:12,12:05\n"
                "unit,1,running,12:14,12:10\n"
            ),
            "controller.log": (
                "12:16 bundle/1 CANCELLED (delayed delivery)\n"
                "12:19 unit/1 HEARTBEAT\n"
                "12:24 docs/1 CANCELLED\n"
                "12:25 render/1 PROGRESS frame=16\n"
                "12:27 bundle/2 NOTICE log stream idle\n"
                "12:28 lint/1 CANCEL_REQUESTED\n"
                "12:29 snapshot cut (now)\n"
            ),
        },
        {"hung": ["bundle", "lint"], "cancelled": ["docs"], "wait": ["index", "render", "unit"]},
        {"hung": ["bundle"], "cancelled": ["docs", "lint"], "wait": ["index", "render", "unit"]},
    )

    yield (
        "green-wrapper",
        "The test step is green but the job is red. Decide whether a retry would hide a real "
        "failure. Follow the failure routing guide."
        + schema + "cause (string: test, upload, or runner), retry (boolean), and failures "
        "(array of test names still failing in this execution)." + lists,
        {
            "routing.md": (
                "A complete test report for this execution overrides the shell status. Use the final\n"
                "try per test; any remaining failure routes to test, no automatic retry. Otherwise\n"
                "route a failed upload to upload, or a lost worker to runner; retry either.\n"
            ),
            "job.log": (
                "execution=blue\n"
                "shell: pipefail off\n"
                "$ run-tests | tee test.log\n"
                "FAIL parse_empty\nFAIL trim_tail\n2 failed; retrying\n"
                "pipeline exit=0\nstep tests: success\n"
                "step upload: service unavailable; exit=1\njob: failure\n"
            ),
            "reports.csv": (
                "execution,complete,test,try,result\n"
                "blue,yes,trim_tail,2,fail\nblue,yes,parse_empty,2,pass\n"
                "blue,yes,trim_tail,1,fail\nblue,yes,parse_empty,1,fail\n"
                "gold,yes,trim_tail,1,pass\ngold,yes,parse_empty,1,pass\n"
            ),
        },
        {"cause": "test", "retry": False, "failures": ["trim_tail"]},
        {"cause": "upload", "retry": True, "failures": []},
    )

    yield (
        "merge-ref",
        "Can this change leave the merge queue? Reconstruct the effective required checks "
        "from the webhook dump, not just the latest notification."
        + schema + "revision (string evaluated), ready (boolean), failed, pending, and missing "
        "(arrays of required check names, omitting passing checks)." + lists,
        {
            "queue.txt": "head=oak\nprevious_group=elm\nactive_group=ash\n",
            "protection.md": (
                "Only the active merge group counts. Required checks by publisher:\n"
                "builder: compile, unit, smoke\nauditor: licenses, policy\n"
                "Match revision, publisher and name, then take the highest attempt and within it\n"
                "the greatest sequence number. No match means missing. Running or queued means\n"
                "pending. Failure or cancellation means failed. Ready iff all required checks pass.\n"
            ),
            "deliveries.csv": (
                "revision,publisher,name,attempt,seq,state\n"
                "ash,builder,unit,1,9,pass\nash,builder,compile,1,4,pass\n"
                "ash,builder,unit,2,1,queued\nash,auditor,policy,1,5,failure\n"
                "ash,builder,licenses,1,7,pass\nash,builder,policy,2,6,pass\n"
                "ash,builder,smoke,2,3,pass\nash,builder,compile,1,1,running\n"
                "oak,builder,unit,3,5,pass\nelm,auditor,licenses,1,8,pass\n"
                "ash,builder,smoke,1,8,cancellation\nash,builder,preview,1,5,failure\n"
            ),
        },
        {"revision": "ash", "ready": False, "failed": ["policy"], "pending": ["unit"], "missing": ["licenses"]},
        {"revision": "ash", "ready": False, "failed": [], "pending": ["unit"], "missing": []},
    )

    yield (
        "fail-fast",
        "The matrix stopped halfway through. Identify the initiating failure and propose the "
        "smallest recovery set under the fail-fast playbook."
        + schema + "trigger (job name string), rerun (array of job names to rerun now), and "
        "defer (array of unfinished required job names blocked by a manual hold)." + lists,
        {
            "playbook.md": (
                "Use the controller's stop event for the trigger. If the trigger was evicted before\n"
                "tests, rerun it and all required jobs cancelled by that stop. Include required\n"
                "skipped dependents transitively, assuming reruns pass. A manual hold defers the\n"
                "held job and its entire downstream chain, even with other rerunnable parents.\n"
                "Keep successes. Optional jobs are never part of recovery.\n"
            ),
            "plan.txt": (
                "required: build east west north join package report ship\noptional: preview\n"
                "build -> east west north preview\neast west -> join\njoin -> package\n"
                "north join -> report\npackage report -> ship\n"
            ),
            "controller.log": (
                "build success\nnorth manual_hold\nwest worker_evicted phase=checkout\n"
                "stop matrix source=west\neast cancelled reason=matrix_stop\n"
                "preview cancelled reason=matrix_stop\njoin package report ship skipped\n"
            ),
            "console.log": "east: FAIL interrupted while awaiting fixture\nwest: no test output\n",
        },
        {"trigger": "west", "rerun": ["east", "join", "package", "west"], "defer": ["north", "report", "ship"]},
        {"trigger": "west", "rerun": ["east", "join", "package", "report", "ship", "west"], "defer": ["north"]},
    )

    yield (
        "quarantine-window",
        "Sort the nightly failures for the release meeting. Which are covered by the temporary "
        "quarantine, which recovered, and which still block?"
        + schema + "block, quarantine, and recovered, each an array of case IDs. Include each "
        "case that failed at least once in the nightly exactly once." + lists,
        {
            "policy.md": (
                "Evaluate exceptions at nightly start, not finish. Valid from start inclusive to\n"
                "expiry exclusive. Match test, parameter, platform AND final failure signature\n"
                "exactly. Highest try wins; a final pass after failure always counts as recovered.\n"
                "Any final failure without a valid exception blocks. Times in UTC.\n"
            ),
            "nightly.txt": "start=04:30 finish=05:12 date=2032-02-03\n",
            "exceptions.csv": (
                "test,param,platform,signature,start,expiry\n"
                "layout,wide,desktop,drift,2032-02-02T00:00,2032-02-03T05:00\n"
                "layout,narrow,desktop,drift,2032-02-01T00:00,2032-02-03T04:30\n"
                "clock,utc,mobile,late,2032-02-03T04:30,2032-02-04T00:00\n"
            ),
            "nightly.csv": (
                "id,test,param,platform,try,result,signature\n"
                "a,layout,wide,desktop,1,fail,drift\nb,layout,narrow,desktop,1,fail,drift\n"
                "c,layout,wide,mobile,1,fail,drift\nd,clock,utc,mobile,2,fail,early\n"
                "e,clock,utc,mobile,1,fail,late\nf,clock,utc,desktop,1,pass,-\n"
                "d,clock,utc,mobile,1,fail,late\ne,clock,utc,mobile,2,pass,-\n"
            ),
        },
        {"block": ["b", "c", "d"], "quarantine": ["a"], "recovered": ["e"]},
        {"block": ["a", "b", "c", "d"], "quarantine": [], "recovered": ["e"]},
    )

    yield (
        "retry-budget",
        "We had a package mirror outage. Route the current red jobs without wasting the "
        "remaining automatic retries. Apply the incident runbook to each job."
        + schema + "retry, escalate, and fix, arrays of job names partitioning the current reds." + lists,
        {
            "incident.md": (
                "Mirror incident: [08:10,08:25) UTC today, read timeouts and HTTP 503 only.\n"
                "Use the first fatal event per current job, not warnings or cleanup. Mirror errors\n"
                "matching incident time and symptom, and worker preemptions at any time, are\n"
                "transient. Route other causes to fix. For transient failures retry unless two\n"
                "automatic retries already started for this revision and job; then escalate.\n"
                "Each row records a distinct request. Initial runs, manual retries and requests\n"
                "withdrawn before starting do not spend this budget.\n"
            ),
            "current.log": (
                "revision=maple all times UTC\n"
                "08:09 format WARN mirror read timeout\n08:10 format FATAL mirror HTTP 503\n"
                "08:12 build FATAL mirror HTTP 403\n08:16 build CLEANUP mirror HTTP 503\n"
                "08:18 unit FATAL assertion: expected sorted keys\n08:19 unit FATAL mirror read timeout\n"
                "08:22 lint FATAL mirror read timeout\n08:25 docs FATAL mirror HTTP 503\n"
                "08:28 bundle FATAL worker preempted\n"
            ),
            "requests.csv": (
                "revision,job,type,state\nmaple,format,auto,started\nmaple,format,manual,started\n"
                "pine,format,auto,started\nmaple,lint,auto,started\nmaple,lint,auto,started\n"
                "maple,bundle,auto,started\nmaple,bundle,auto,withdrawn_before_start\n"
            ),
        },
        {"retry": ["bundle", "format"], "escalate": ["lint"], "fix": ["build", "docs", "unit"]},
        {"retry": ["bundle", "format", "unit"], "escalate": ["lint"], "fix": ["build", "docs"]},
    )

    yield (
        "artifact-lineage",
        "A toolchain rebuild landed midway through the release workflow. Which green jobs can "
        "we keep, and which outputs need to be regenerated before publishing?"
        + schema + "keep and rebuild (arrays of current job names), and publish (boolean, "
        "true only if nothing needs rebuilding). Order rebuild by dependency waves as specified "
        "in the handbook; sort keep lexicographically. Include each job exactly once.",
        {
            "handbook.md": (
                "Use the selected successful attempt per job. Its consumed artifact digests must\n"
                "equal the selected producers' outputs. A different attempt producing the same\n"
                "digest is interchangeable. Rebuild on any mismatch, then invalidate all consumers\n"
                "transitively even if their recorded digests currently match. For rebuild order,\n"
                "emit all jobs without remaining invalid dependencies as a wave, alphabetically,\n"
                "then remove that entire wave and repeat. Inputs list producer:digest pairs.\n"
            ),
            "selected.txt": "tools=2\nassets=2\nweb=1\ncli=1\nmanual=1\nzip=1\nindex=1\naudit=1\n",
            "provenance.txt": (
                "job/attempt output inputs\ntools/1 t1 -\ntools/2 t2 -\nassets/1 a1 -\nassets/2 a1 -\n"
                "web/1 w1 tools:t1 assets:a1\ncli/1 c1 tools:t1\nmanual/1 m1 assets:a1\n"
                "zip/1 z1 web:w1 cli:c1\nindex/1 i1 zip:z1 manual:m1\naudit/1 u1 cli:c1\n"
            ),
            "dashboard.txt": "All selected attempts passed. No missing uploads.\n",
        },
        {"keep": ["assets", "manual", "tools"], "rebuild": ["cli", "web", "audit", "zip", "index"], "publish": False},
        {"keep": ["assets", "audit", "index", "manual", "tools", "zip"], "rebuild": ["cli", "web"], "publish": False},
    )

    yield (
        "shard-holes",
        "The dashboard claims full coverage after a partial matrix retry. Audit the actual "
        "test receipts and recommend just the shards we still need."
        + schema + "missing (array of required test names without valid receipts), duplicate "
        "(array of required names executed by multiple valid shards), and rerun (array of "
        "assigned shard names needed to fill the holes)." + lists,
        {
            "coverage.md": (
                "Per shard, use only the latest started attempt on the target revision; never\n"
                "fall back after cancellation. Only successful attempts with sealed receipts\n"
                "count. Each distinct test name counts once for coverage, regardless of which\n"
                "shard ran it. For missing names rerun their assigned shards. Duplicates alone\n"
                "do not require reruns. Receipt key is revision/shard/attempt.\n"
            ),
            "assignment.txt": "target=cedar\nleft: add drop\nmid: list show\nright: open close\nlast: save undo\n",
            "started.csv": (
                "revision,shard,attempt,result\ncedar,left,1,success\ncedar,mid,1,success\n"
                "cedar,mid,2,cancelled\ncedar,right,1,success\ncedar,last,1,success\n"
                "birch,mid,3,success\ncedar,last,2,success\n"
            ),
            "receipts.log": (
                "cedar/left/1 sealed add drop list\ncedar/mid/1 sealed list show\n"
                "cedar/mid/2 sealed show\ncedar/right/1 sealed list open close save\n"
                "cedar/last/1 sealed save undo\nbirch/mid/3 sealed list show\n"
                "cedar/last/2 partial save undo\n"
            ),
        },
        {"missing": ["show", "undo"], "duplicate": ["list"], "rerun": ["last", "mid"]},
        {"missing": [], "duplicate": ["list", "save"], "rerun": []},
    )

    yield (
        "timeout-origin",
        "The slow suite died with exit 137. Before we raise any limits, determine which "
        "deadline fired first and whether the memory alert belongs to this attempt."
        + schema + "cause (string: job_timeout, step_timeout, or oom), deadline (UTC HH:MM "
        "string of the earlier configured deadline), memory_alert (boolean for a matching "
        "OOM kill), and owner (string: workflow, suite, or capacity per runbook).",
        {
            "limits.md": (
                "Job budget: 45 minutes from controller dispatch, including setup but excluding\n"
                "explicit controller pauses. Queue time does not count. Test step budget: 30\n"
                "minutes from step start. Both timers use elapsed minutes, not log activity.\n"
                "At either deadline send TERM, then KILL after 2 minutes. An earlier OOM kill\n"
                "on the exact worker AND lease takes precedence. Route job_timeout to workflow,\n"
                "step_timeout to suite and oom to capacity. Times UTC on the same day.\n"
            ),
            "controller.log": (
                "09:00 queued\n09:12 dispatched worker=sand lease=violet\n09:16 paused\n"
                "09:23 resumed\n09:36 test step started\n10:04 TERM sent\n10:06 KILL sent\n"
            ),
            "suite.log": "10:03 running large fixture\n10:06 process exited 137\n",
            "memory.log": (
                "09:59 sand amber oom_kill\n10:01 dune violet oom_kill\n10:02 sand violet high_watermark\n"
            ),
        },
        {"cause": "job_timeout", "deadline": "10:04", "memory_alert": False, "owner": "workflow"},
        {"cause": "oom", "deadline": "10:04", "memory_alert": True, "owner": "capacity"},
    )

    yield (
        "publish-replay",
        "The publish jobs all timed out waiting for acknowledgements. Work out which retries "
        "would risk duplicate releases using the registry reconciliation policy."
        + schema + "done, retry, and review, arrays of package names partitioning the publish plan."
        + lists,
        {
            "reconcile.md": (
                "For the planned package and version, use the registry event with greatest offset\n"
                "at or below the confirmed watermark. A committed matching digest is done, even\n"
                "without an acknowledgement. A conflicting digest or a pending transaction needs\n"
                "review. If absent or aborted, retry only when the watermark covers the request's\n"
                "fence (watermark >= fence); otherwise review. Events above the watermark are\n"
                "speculative. Offsets and fences are decimal integers.\n"
            ),
            "publish.csv": (
                "package,version,digest,fence\nbrush,2,b2,98\ncanvas,3,c3,99\nink,2,i2,100\n"
                "paper,1,p1,103\npen,1,n1,97\nstamp,4,s4,96\n"
            ),
            "registry.log": (
                "offset package version digest state\n95 brush 2 b2 committed\n"
                "94 brush 2 b2 pending\n97 canvas 3 old committed\n98 ink 2 i2 aborted\n"
                "99 pen 1 n1 pending\n100 stamp 3 s3 committed\n101 paper 1 p1 committed\n"
            ),
            "replica.txt": "confirmed_watermark=100\nlatest_observed=101\n",
        },
        {"done": ["brush"], "retry": ["ink", "stamp"], "review": ["canvas", "paper", "pen"]},
        {"done": ["brush", "paper"], "retry": ["ink", "stamp"], "review": ["canvas", "pen"]},
    )
