"""Offline decisions about interrupted workers, using only synthetic evidence."""


def cases():
    yield (
        "lost-window",
        "I closed the review window mid-pass. Which reviews should we pick back up? "
        "Use the handoff rules. Write decision.json as a JSON object with exactly the keys "
        "resume, cancelled, done. Each value is an array of review names (strings) in "
        "queue order. Put every queued review in exactly one array.",
        {
            "queue.txt": "spelling\nlinks\nexamples\nheadings\nfootnotes\n",
            "handoff.md": (
                "All workers have exited. Only reviews listed in accepted.txt are done, even "
                "if a worker reported completion. For open reviews, only an editor's "
                "withdrawal cancels the request. Closing the window stops the workers, not "
                "their assignments. Resume every other open review, including drafts.\n"
            ),
            "window.log": (
                "spelling: draft saved\nlinks: checking references\nexamples: draft saved\n"
                "headings: worker reports complete\nfootnotes: reply pending\n"
                "window closed; cancelled all local tasks\n"
            ),
            "editor.txt": "Withdraw examples. Keep the rest of the pass.\n",
            "accepted.txt": "footnotes\nlinks\n",
        },
        {"resume": ["spelling", "headings"], "cancelled": ["examples"], "done": ["links", "footnotes"]},
        {"resume": ["spelling"], "cancelled": ["examples"], "done": ["links", "headings", "footnotes"]},
    )

    yield (
        "slot-reuse",
        "The caption desk recycled worker slots before all the messages came back. "
        "Reconcile the current assignments. Write decision.json as a JSON object with "
        "exactly one key, plan, containing one object per current slot in increasing numeric "
        "slot order. Each object has just slot (integer), title (string) and action (one of "
        "the strings resume, restart, cancelled, done).",
        {
            "desk.md": (
                "All workers stopped. Match messages by both slot and generation. "
                "A matching acceptance means done; otherwise a matching withdrawal means "
                "cancelled. For the rest, resume from a draft only if its title AND source "
                "edition match. Drafts are portable across slots. Restart if no usable draft.\n"
            ),
            "assignments.csv": (
                "slot,generation,title,edition\n10,3,brook,2\n2,8,reef,4\n"
                "7,2,mesa,1\n5,6,grove,3\n3,9,delta,1\n"
            ),
            "inbox.csv": (
                "slot,generation,message\n7,2,acceptance\n2,7,withdrawal\n10,2,acceptance\n"
                "5,6,withdrawal\n3,8,acceptance\n7,1,withdrawal\n"
            ),
            "drafts.csv": "saved_by_slot,title,edition\n7,reef,4\n10,brook,1\n5,grove,3\n2,delta,1\n",
        },
        {"plan": [
            {"slot": 2, "title": "reef", "action": "resume"},
            {"slot": 3, "title": "delta", "action": "resume"},
            {"slot": 5, "title": "grove", "action": "cancelled"},
            {"slot": 7, "title": "mesa", "action": "done"},
            {"slot": 10, "title": "brook", "action": "restart"},
        ]},
        {"plan": [
            {"slot": 2, "title": "reef", "action": "cancelled"},
            {"slot": 3, "title": "delta", "action": "done"},
            {"slot": 5, "title": "grove", "action": "cancelled"},
            {"slot": 7, "title": "mesa", "action": "done"},
            {"slot": 10, "title": "brook", "action": "done"},
        ]},
    )

    yield (
        "shared-prep",
        "Our publication build stopped after one edition was dropped. Figure out which "
        "workers still have a purpose before I bring them back. Write decision.json as a "
        "JSON object with exactly four arrays: ready, blocked, done, unneeded. Partition "
        "all task names from build.txt between them, once each, as strings in alphabetical "
        "order within each array. Use the build guide's definitions.",
        {
            "build.txt": (
                "print: layout plates\nweb: layout links\nreader: audio\nlayout: text fonts\n"
                "plates: colors\ntext: glossary\nlinks: text\naudio: script\n"
                "fonts:\ncolors:\nglossary:\nscript:\n"
            ),
            "editions.txt": "print withdrawn\nweb requested\nreader requested\n",
            "results.txt": "accepted audio\ndraft layout\naccepted fonts\naccepted plates\ndraft links\n",
            "guide.md": (
                "Each line is task: direct prerequisites. Only requested editions create demand. "
                "All accepted tasks are done, even on dropped branches. From each requested "
                "edition, follow prerequisites recursively but stop at accepted results; "
                "they are self-contained. Drafts do not satisfy dependencies. Unfinished "
                "tasks outside this walk are unneeded. Of the unfinished tasks reached, "
                "those with every prerequisite already accepted are ready now (including "
                "leaves); the rest are blocked. Do not simulate further completions.\n"
            ),
        },
        {
            "ready": ["glossary", "reader"],
            "blocked": ["layout", "links", "text", "web"],
            "done": ["audio", "fonts", "plates"],
            "unneeded": ["colors", "print", "script"],
        },
        {
            "ready": ["glossary", "reader", "script"],
            "blocked": ["layout", "links", "text", "web"],
            "done": ["audio", "fonts", "plates"],
            "unneeded": ["colors", "print"],
        },
    )

    yield (
        "page-cursor",
        "The scan workers died with some pages still in memory. Give me safe restart "
        "cursors for the binders. Write decision.json as a JSON object with exactly "
        "resume, done, cancelled. resume is an array of objects with only binder (string) "
        "and next_page (integer); done and cancelled are arrays of binder names (strings). "
        "Include every binder once, preserving manifest order within each array.",
        {
            "manifest.csv": (
                "binder,edition,pages\npine,b,8\nash,c,4\nelm,a,7\nfir,d,5\n"
                "oak,a,6\nyew,b,3\n"
            ),
            "scan.md": (
                "Exclude withdrawals as cancelled first. Pages run from 1 through pages. "
                "Only verified ranges for the manifest edition are durable. Both endpoints "
                "are included. Combine overlapping and adjacent ranges, regardless of write "
                "order. A complete binder is done. Otherwise resume at its first missing "
                "page, even if later pages were saved. The display cursor is speculative.\n"
            ),
            "ranges.csv": (
                "binder,edition,first,last,state\npine,b,5,8,verified\npine,a,1,4,verified\n"
                "pine,b,1,3,verified\nash,c,3,4,verified\nelm,a,1,6,verified\n"
                "fir,d,2,5,verified\noak,a,3,4,verified\npine,b,4,4,staged\n"
                "ash,c,1,2,verified\nyew,b,1,3,verified\noak,a,1,3,verified\n"
                "oak,a,6,6,verified\nfir,c,1,5,verified\n"
            ),
            "withdrawals.txt": "elm\n",
            "display.txt": "last scanned: pine 8, ash 4, elm 6, fir 5, oak 6, yew 3\n",
        },
        {
            "resume": [
                {"binder": "pine", "next_page": 4},
                {"binder": "fir", "next_page": 1},
                {"binder": "oak", "next_page": 5},
            ],
            "done": ["ash", "yew"], "cancelled": ["elm"],
        },
        {
            "resume": [{"binder": "fir", "next_page": 1}, {"binder": "oak", "next_page": 5}],
            "done": ["pine", "ash", "yew"], "cancelled": ["elm"],
        },
    )

    yield (
        "live-claims",
        "I lost the coordinator, but some index workers may still be running. Which "
        "partitions can be reassigned at tick 80? Write decision.json as a JSON object "
        "with only reassign, leave_running, cancelled, done. Each is an array of partition "
        "names (strings), sorted alphabetically. Classify every partition in claims.csv "
        "exactly once using the claim protocol.",
        {
            "protocol.md": (
                "The highest numeric term for each partition is its only valid claim. "
                "Ignore all events from earlier terms, even if they arrived later. "
                "A seal in the current term closes the partition as done. Next honor "
                "withdrawals as cancelled (they apply to the whole partition). Otherwise "
                "leave_running if the current claim expires strictly after the current "
                "tick and has not been released. Release is final within its term. "
                "Reassign everything else. Heartbeats alone do not extend claims.\n"
            ),
            "claims.csv": (
                "partition,term,expires\nblue,9,95\nrose,3,79\nsand,1,84\n"
                "lime,4,82\nblue,10,80\nplum,2,85\nrose,4,93\n"
                "teal,8,70\nplum,1,76\nrust,5,77\n"
            ),
            "events.csv": (
                "partition,term,event\nrose,3,release\nsand,1,release\nblue,9,seal\n"
                "teal,8,seal\nplum,1,seal\nsand,1,heartbeat\nrust,5,heartbeat\n"
            ),
            "withdrawals.txt": "lime\n",
        },
        {
            "reassign": ["blue", "rust", "sand"], "leave_running": ["plum", "rose"],
            "cancelled": ["lime"], "done": ["teal"],
        },
        {
            "reassign": ["rust", "sand"], "leave_running": ["blue", "plum", "rose"],
            "cancelled": ["lime"], "done": ["teal"],
        },
    )

    yield (
        "lost-receipts",
        "The bulletin worker stopped during delivery. I want to avoid duplicate sends, "
        "including ones from earlier attempts. Reconcile the outbox using delivery.md. "
        "Write decision.json as a JSON object with exactly the keys retry, verify, "
        "cancelled, delivered. Each value is an array of bulletin codes (strings) in "
        "outbox order. Include each current bulletin exactly once.",
        {
            "delivery.md": (
                "Match attempts to the outbox by code AND revision. Group receipts by "
                "attempt number. A sent receipt on ANY matching attempt proves delivery, "
                "even if the request was later withdrawn. Next, a withdrawal means "
                "cancelled. For open items, verify if any dispatched attempt has no final "
                "receipt. Only sent and rejected are final. Preparing a draft does not "
                "dispatch it. Retry all other open items, including unsent drafts.\n"
            ),
            "outbox.csv": "code,revision\nK,2\nB,1\nM,3\nD,1\nA,2\nG,1\nE,4\nR,2\n",
            "attempts.csv": (
                "number,code,revision,stage\n1,K,1,dispatched\n2,B,1,dispatched\n"
                "3,M,3,dispatched\n4,D,1,prepared\n5,A,2,dispatched\n6,G,1,dispatched\n"
                "7,E,4,dispatched\n8,R,2,dispatched\n9,B,1,dispatched\n"
                "10,M,3,dispatched\n11,K,2,dispatched\n12,E,4,prepared\n"
            ),
            "receipts.csv": (
                "number,status\n1,sent\n3,sent\n2,queued\n5,queued\n6,sent\n"
                "7,queued\n9,rejected\n11,rejected\n8,rejected\n"
            ),
            "withdrawn.txt": "G\nA\n",
        },
        {
            "retry": ["K", "D", "R"], "verify": ["B", "E"],
            "cancelled": ["A"], "delivered": ["M", "G"],
        },
        {
            "retry": ["K", "B", "D", "E", "R"], "verify": ["M"],
            "cancelled": ["A"], "delivered": ["G"],
        },
    )

    yield (
        "retry-budget",
        "The test queue froze during a series of retries. At minute 60, reconstruct "
        "the next eligible run for each suite under the retry policy. Write decision.json "
        "as a JSON object with exactly now, later, exhausted, cancelled, passed. later is "
        "an array of objects with only suite (string) and minute (absolute integer minute), "
        "ordered by minute then suite name. All other values are alphabetical arrays of "
        "suite names (strings). Place every suite on the roster exactly once.",
        {
            "roster.txt": "render\nparse\nlayout\nforms\nsearch\nexport\nimport\nmenus\nsort\n",
            "policy.md": (
                "No workers remain live. A pass closes a suite; next exclude withdrawn "
                "suites as cancelled. For each remaining suite count distinct failed "
                "attempts since its most recent reset (strictly later minute), or from "
                "the beginning if no reset. Duplicate reports count once. Interruptions "
                "neither count nor reset the timer. Three failures exhaust the budget. "
                "After one failure wait 5 minutes; after two wait 12 minutes, measured "
                "from the last failure. Eligible at or before the current minute, or no "
                "failures, means now. Otherwise report the eligibility minute in later.\n"
            ),
            "reports.csv": (
                "suite,attempt,minute,outcome\nrender,1,40,fail\nlayout,1,20,fail\n"
                "parse,1,55,fail\nforms,1,31,fail\nlayout,2,28,fail\nimport,1,41,fail\n"
                "render,2,51,fail\nsearch,1,57,pass\nforms,2,45,fail\nlayout,3,47,fail\n"
                "render,2,51,fail\nexport,1,58,fail\nimport,2,53,fail\nmenus,1,59,fail\n"
                "forms,3,57,fail\nparse,2,59,interrupted\nsort,1,60,interrupted\n"
            ),
            "controls.txt": "50 reset forms\n55 reset import\n60 withdraw menus\n",
        },
        {
            "now": ["import", "parse", "sort"],
            "later": [
                {"suite": "forms", "minute": 62},
                {"suite": "export", "minute": 63},
                {"suite": "render", "minute": 63},
            ],
            "exhausted": ["layout"], "cancelled": ["menus"], "passed": ["search"],
        },
        {
            "now": ["import", "parse", "sort"],
            "later": [{"suite": "forms", "minute": 62}, {"suite": "export", "minute": 63}],
            "exhausted": ["layout", "render"], "cancelled": ["menus"], "passed": ["search"],
        },
    )

    yield (
        "split-batches",
        "The illustration workers stopped after we split and reassigned several batches. "
        "What exact frame ranges still need drawing? Apply the reuse policy and write "
        "decision.json as a JSON object with just the key redraw. Its value is an array "
        "of objects with only reel (string), first and last (inclusive integers). Return "
        "one object per maximal consecutive range per reel, sorted by reel alphabetically "
        "then first ascending. Omit reels with no work left.",
        {
            "reuse.md": (
                "Each request covers an inclusive frame range. Keep a frame if at least "
                "one non-withdrawn request needs it. A saved frame from ANY batch, even "
                "a withdrawn one, satisfies all requests for that reel if accepted in the "
                "current palette. Drafts and older palettes do not count. Redraw only "
                "needed frames not satisfied, once each. Merge across batch boundaries.\n"
            ),
            "palette.txt": "dawn gold\ndusk violet\nnoon pearl\n",
            "batches.csv": (
                "batch,reel,first,last\nA,dusk,1,12\nB,dawn,1,9\nC,dawn,7,15\n"
                "D,noon,2,9\nE,dusk,8,19\nF,dawn,14,22\nG,dusk,20,25\nH,dawn,23,25\n"
            ),
            "withdrawn.txt": "A\nC\n",
            "saved.csv": (
                "batch,palette,first,last,state\nA,violet,8,10,accepted\nB,gold,1,3,accepted\n"
                "C,gold,8,15,accepted\nB,gold,5,6,draft\nD,pearl,2,9,accepted\n"
                "E,blue,11,18,accepted\nE,violet,13,15,accepted\nF,gold,18,20,accepted\n"
                "G,violet,22,25,accepted\nH,gold,25,25,accepted\n"
            ),
        },
        {"redraw": [
            {"reel": "dawn", "first": 4, "last": 7},
            {"reel": "dawn", "first": 16, "last": 17},
            {"reel": "dawn", "first": 21, "last": 24},
            {"reel": "dusk", "first": 11, "last": 12},
            {"reel": "dusk", "first": 16, "last": 21},
        ]},
        {"redraw": [
            {"reel": "dawn", "first": 4, "last": 9},
            {"reel": "dawn", "first": 14, "last": 17},
            {"reel": "dawn", "first": 21, "last": 24},
            {"reel": "dusk", "first": 8, "last": 12},
            {"reel": "dusk", "first": 16, "last": 21},
        ]},
    )

    yield (
        "checkpoint-replay",
        "We recovered a translation checkpoint and two overlapping journal fragments. "
        "Reconstruct the final queue, including requests reopened by the editor. Write "
        "decision.json as a JSON object with only resume, restart, cancelled, done. Each "
        "is an array of language codes (strings) in alphabetical order. Account for every "
        "checkpoint language exactly once using replay.md.",
        {
            "replay.md": (
                "The checkpoint includes all events through sequence 40. Merge both "
                "fragments by increasing numeric sequence, ignoring already included "
                "events and replaying each sequence only once. NEW advances the language "
                "by one edition and sets it to empty, even if cancelled or done. Other "
                "events apply only to the named edition while empty or draft: SAVE sets "
                "draft, DROP sets cancelled, ACCEPT sets done. Both done and cancelled "
                "are terminal for that edition. Workers are all stopped. Resume draft "
                "translations and restart empty ones.\n"
            ),
            "checkpoint.csv": (
                "language,edition,state\nfr,4,cancelled\nes,3,draft\npt,2,empty\n"
                "de,2,done\nnl,1,draft\nit,5,draft\nsv,3,empty\n"
            ),
            "fragment-a.txt": (
                "38 NEW pt\n41 NEW fr\n43 DROP es 3\n45 NEW de\n47 NEW it\n"
                "49 SAVE pt 2\n51 ACCEPT nl 1\n53 DROP de 2\n55 ACCEPT it 5\n"
            ),
            "fragment-b.txt": (
                "40 SAVE nl 1\n42 SAVE fr 5\n44 ACCEPT es 3\n46 DROP fr 4\n47 NEW it\n"
                "48 SAVE it 6\n50 ACCEPT de 3\n52 DROP nl 1\n54 DROP sv 3\n56 NEW pt\n"
            ),
        },
        {
            "resume": ["fr", "it"], "restart": ["pt"],
            "cancelled": ["es", "sv"], "done": ["de", "nl"],
        },
        {
            "resume": ["fr"], "restart": ["it", "pt"],
            "cancelled": ["es", "sv"], "done": ["de", "nl"],
        },
    )

    yield (
        "first-wave",
        "I can bring back only part of our documentation crew right now. Plan the "
        "first wave under dispatch.md without duplicating ongoing edits. Write "
        "decision.json as a JSON object with exactly launch, waiting, running, cancelled, "
        "done. launch is an array in dispatch order of objects with only task (string) "
        "and mode (string resume or restart). Other values are alphabetical arrays of "
        "task names (strings). Include each task from tasks.csv once overall.",
        {
            "dispatch.md": (
                "There are four worker seats total. Match evidence by task AND revision. "
                "First classify accepted work as done, then withdrawals as cancelled, then "
                "live workers as running. Only running workers occupy seats and lock their "
                "whole section. Other tasks are candidates, including interrupted ones.\n"
                "Scan candidates once by descending numeric priority, breaking ties by "
                "task name alphabetically. Launch if a seat is free, the section is "
                "unlocked and the prerequisite is '-' or already done. A launch uses a "
                "seat and locks the section but does not complete the task. Skip ineligible "
                "tasks and continue scanning. Every skipped candidate is waiting. Resume "
                "only from a matching draft; otherwise restart.\n"
            ),
            "tasks.csv": (
                "task,revision,section,priority,prerequisite\nintro,2,front,9,-\n"
                "examples,3,guide,8,terms\nterms,2,back,6,-\nfaq,1,back,10,examples\n"
                "index,2,back,7,terms\nsetup,4,guide,9,-\ncredits,1,front,6,-\n"
                "tour,2,guide,8,-\nnotes,3,extras,7,-\nsummary,2,appendix,6,-\n"
                "tips,1,extras,11,-\n"
            ),
            "workers.csv": (
                "task,revision,status\ncredits,1,live\nsetup,3,live\nintro,2,interrupted\n"
                "examples,3,interrupted\nindex,2,interrupted\nnotes,3,interrupted\n"
            ),
            "editor.txt": "accepted terms 2\naccepted index 1\nwithdrawn tips 1\nwithdrawn setup 4\n",
            "drafts.txt": "examples 3\nindex 1\nnotes 3\nsummary 2\nintro 2\n",
        },
        {
            "launch": [
                {"task": "examples", "mode": "resume"},
                {"task": "index", "mode": "restart"},
                {"task": "notes", "mode": "resume"},
            ],
            "waiting": ["faq", "intro", "summary", "tour"],
            "running": ["credits"], "cancelled": ["setup", "tips"], "done": ["terms"],
        },
        {
            "launch": [
                {"task": "examples", "mode": "resume"},
                {"task": "index", "mode": "restart"},
                {"task": "notes", "mode": "resume"},
                {"task": "summary", "mode": "resume"},
            ],
            "waiting": ["faq", "intro", "tour"],
            "running": ["credits"], "cancelled": ["setup", "tips"], "done": ["terms"],
        },
    )
