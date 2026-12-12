"""Synthetic integration decisions paired with plausible but incorrect plans."""


def cases():
    yield (
        "split-index",
        "Prepare a commit plan for the empty-title bug only. The index already contains someone "
        "else's work. Start the commit from HEAD and preserve the staging state of everything "
        "outside the ticket. In decision.json write a JSON object with exactly three arrays of "
        "hunk ID strings: commit (in the fix), staged (left in the index but not committed), "
        "unstaged (left only in the working tree). Partition all hunks, sorting each array "
        "lexicographically. Hunks are independently selectable even within a file.",
        {
            "ticket.md": (
                "Treat an empty title like a missing title in the list and detail views. Include "
                "the regression checks for both views. Keep existing whitespace and export behavior.\n"
            ),
            "index.diff": (
                "# HEAD to index\n"
                "H7 list.py: row_limit = 30 -> row_limit = 60\n"
                "H2 detail.py: if title is None: -> if title is None or title == '':\n"
                "H6 tests/list.py: expect_rows(30) -> expect_rows(60)\n"
            ),
            "worktree.diff": (
                "# index to working tree\n"
                "H8 tests/list.py: + expect_title('', '(untitled)')\n"
                "H3 detail.py: return title -> return title.strip()\n"
                "H5 export.py: + if title == '': title = '(untitled)'\n"
                "H4 tests/detail.py: + expect_title('', '(untitled)')\n"
                "H1 list.py: if title is None: -> if title is None or title == '':\n"
            ),
        },
        {"commit": ["H1", "H2", "H4", "H8"], "staged": ["H6", "H7"], "unstaged": ["H3", "H5"]},
        {"commit": ["H1", "H2", "H4", "H6", "H7", "H8"], "staged": [], "unstaged": ["H3", "H5"]},
    )

    yield (
        "theme-merge",
        "Two branches edited the same theme. Plan the safe three-way merge, flagging only "
        "genuine conflicts for design review. The three JSON snapshots are complete. For each "
        "key accept agreement or the sole change relative to base. Absence counts as a value, "
        "distinct from null. In decision.json write a JSON object with exactly: merged (object "
        "of all resolved present keys with their final JSON values, including unchanged ones), "
        "deleted (array of resolved absent keys), conflicts (array of keys with divergent "
        "two-sided changes). Omit conflicts from the other fields. Sort key arrays "
        "lexicographically; object order is immaterial.",
        {
            "base.json": (
                '{"ink":"navy","paper":"snow","line":1,"glow":true,"pad":4,'
                '"label":"short","icon":"moon","shadow":null,"scale":2}\n'
            ),
            "upstream.json": (
                '{"ink":"black","paper":"snow","line":2,"pad":6,"icon":null,'
                '"scale":2,"focus":"blue","radius":3}\n'
            ),
            "topic.json": (
                '{"ink":"navy","paper":"sand","line":2,"glow":false,"pad":8,'
                '"icon":"moon","shadow":null,"scale":2,"focus":"gold","grid":true}\n'
            ),
        },
        {
            "merged": {
                "grid": True, "icon": None, "ink": "black", "line": 2,
                "paper": "sand", "radius": 3, "scale": 2,
            },
            "deleted": ["label", "shadow"],
            "conflicts": ["focus", "glow", "pad"],
        },
        {
            "merged": {
                "glow": False, "grid": True, "icon": None, "ink": "black",
                "line": 2, "paper": "sand", "radius": 3, "scale": 2,
            },
            "deleted": ["label", "shadow"],
            "conflicts": ["focus", "pad"],
        },
    )

    yield (
        "delay-port",
        "The retry fix was written against an old interface. Pick the one replacement for "
        "the current function body that preserves the new contract and fixes the bug. Also "
        "identify which existing probes would fail on current code before that replacement, "
        "using the contract as the oracle. Write decision.json as a JSON object with exactly "
        "body (one option ID string) and failing (array of probe ID strings in file order). "
        "Expressions use Python 3 semantics.",
        {
            "topic.diff": (
                "# Old callers supplied whole seconds; zero was mistaken for missing.\n"
                "- return seconds or 3\n"
                "+ return 3 if seconds is None else seconds\n"
            ),
            "current.py": "def delay(ms, cap):\n    return min(cap, ((ms or 3000) + 999) // 1000)\n",
            "contract.md": (
                "Inputs are nonnegative integer milliseconds or None. None requests 3 seconds. "
                "Return whole seconds, rounding positive fractions up. Zero means no wait. "
                "Apply the nonnegative whole-second cap even to the default.\n"
            ),
            "options.txt": (
                "A return 3 if ms is None else min(cap, (ms + 999) // 1000)\n"
                "B return min(cap, (3000 if ms is None else ms + 999) // 1000)\n"
                "C return min(cap, (ms or 3000) // 1000)\n"
                "D return min(cap, 3 if ms is None else ms // 1000)\n"
            ),
            "probes.csv": "id,ms,cap\np7,0,1\np1,None,1\np4,1001,4\np8,0,0\np2,0,8\np6,999,3\n",
        },
        {"body": "B", "failing": ["p7", "p2"]},
        {"body": "A", "failing": ["p7", "p2"]},
    )

    yield (
        "shared-outputs",
        "Schedule the pending fixes in parallel waves without racing on shared generated "
        "outputs. Follow the dispatcher rules. Write decision.json as a JSON object with "
        "exactly waves (array of nonempty arrays of job ID strings in dispatch order, earliest "
        "wave first) and blocked (lexicographically sorted array of pending job ID strings "
        "that never run). Do not include external prerequisites in either field.",
        {
            "dispatcher.md": (
                "Start each wave with three free slots and no locks. Scan all remaining jobs "
                "once in ascending ID order. Dispatch each if a slot is free, all prerequisites "
                "finished before this wave, and its locks fit. Skip others and continue scanning. "
                "Readers may share; writers exclude all other access to the same resource. "
                "All dispatched jobs finish together. Stop when no job can dispatch. "
                "Spaces separate multiple prerequisites. Empty fields mean none.\n"
            ),
            "resources.txt": (
                "tokens and palette are aliases for the same output.\n"
                "docs and preview are aliases for the same output. All others are distinct.\n"
            ),
            "external.txt": "schema: already finished\nfont: unavailable for the entire schedule\n",
            "pending.csv": (
                "id,requires,reads,writes\n"
                "D,,palette,preview\nA,schema,,tokens\nG,B D,docs,bundle\n"
                "F,font,,glyphs\nB,,palette,styles\nC,,input,docs\n"
                "I,G E,bundle,report\nH,F A,glyphs,catalog\nE,C,docs,index\nJ,,input,lint\n"
            ),
        },
        {"waves": [["A", "C", "J"], ["B", "D"], ["E", "G"], ["I"]], "blocked": ["F", "H"]},
        {"waves": [["A", "C", "J"], ["B", "D", "E"], ["G"], ["I"]], "blocked": ["F", "H"]},
    )

    yield (
        "patch-budget",
        "Pick the lowest total review-cost stack that completes the stable editor fix. "
        "Use whole patches, honor the freeze and dependencies, and do not pay again for "
        "capabilities already on stable. In decision.json write a JSON object with exactly "
        "apply (array of selected patch ID strings in application order) and cost (integer "
        "sum of their costs). Break equal-cost ties by fewest patches then lexicographically "
        "smallest sorted ID list. For that set, repeatedly apply the lexicographically first "
        "remaining selected patch whose requirements are met.",
        {
            "release.md": (
                "Need all of: parse, escape, roundtrip, diagnostics. No patch touching the "
                "public API is allowed. A capability may be supplied only once, including "
                "what's on stable. All requirements must be supplied before use.\n"
            ),
            "stable.txt": "Already supplied: scanner, offsets. The tokenizer rewrite was reverted.\n",
            "patches.csv": (
                "id,cost,requires,supplies,scope\n"
                "A,2,scanner,parse,internal\nB,1,parse,escape,internal\n"
                "C,1,escape offsets,roundtrip,internal\nD,5,parse,diagnostics,internal\n"
                "E,5,offsets,parse diagnostics,internal\nF,1,scanner,parse diagnostics,public API\n"
                "G,2,scanner,escape roundtrip,internal\nH,1,offsets,offsets diagnostics,internal\n"
                "I,2,mapping,diagnostics,internal\nJ,2,parse,mapping,internal\n"
            ),
        },
        {"apply": ["E", "G"], "cost": 7},
        {"apply": ["E", "B", "C"], "cost": 7},
    )

    yield (
        "migration-rebase",
        "Reconcile the feature migrations after upstream advanced the schema. Use the "
        "migration policy to plan new IDs and rewrite the feature's references. Write "
        "decision.json as a JSON object with exactly ids (object mapping every feature name, "
        "even absorbed ones, to its final integer ID), append (array of newly assigned feature "
        "names in execution order), and refs (array of final integer reference values in "
        "references.csv row order, including unchanged references). Object order is immaterial.",
        {
            "policy.md": (
                "Upstream IDs are immutable. A matching content stamp means the migration "
                "is already applied, regardless of name. For remaining feature migrations, "
                "assign consecutive IDs after the upstream maximum, one at a time. Each time "
                "choose the lowest old ID among migrations whose named prerequisites are "
                "already applied or assigned. References belong to the stated branch, not "
                "a global number space.\n"
            ),
            "upstream.csv": "id,name,stamp\n30,books,bk\n31,author_key,ak\n32,genres,ge\n33,shelves,sh\n",
            "feature.csv": (
                "old_id,name,stamp,requires\n31,aliases,al,writers\n32,writers,ak,books\n"
                "33,ranking,rk,ratings\n34,ratings,rt,books\n35,summary,su,aliases\n"
            ),
            "references.csv": (
                "file,branch,id\nseed,feature,32\nfixture,upstream,32\nreport,feature,33\n"
                "view,feature,31\nlabels,upstream,33\nindex,feature,34\ncache,feature,35\n"
            ),
        },
        {
            "ids": {"aliases": 34, "writers": 31, "ranking": 36, "ratings": 35, "summary": 37},
            "append": ["aliases", "ratings", "ranking", "summary"],
            "refs": [31, 32, 36, 34, 33, 35, 37],
        },
        {
            "ids": {"aliases": 34, "writers": 31, "ranking": 36, "ratings": 35, "summary": 37},
            "append": ["aliases", "ratings", "ranking", "summary"],
            "refs": [31, 31, 36, 34, 36, 35, 37],
        },
    )

    yield (
        "partial-rollback",
        "Back out the experimental layout without reverting later independent work in the "
        "same settings file. Follow the rollback policy and predict the smallest settings "
        "edit. Write decision.json as a JSON object with exactly drop (array of change ID "
        "strings in reverse landing order), set (object of only keys whose value must be "
        "written, with final string values), and remove (lexicographically sorted array of "
        "keys to delete). Do not include unchanged settings. Object order is immaterial.",
        {
            "request.md": (
                "Withdraw L and every change depending on it, directly or transitively. "
                "Only explicit dependencies count. Preserve all other changes. Reconstruct "
                "the desired state by replaying the survivors from base in landing order.\n"
            ),
            "base.ini": "width=wide\nlabels=short\ncolor=plain\nsidebar=left\n",
            "landings.txt": (
                "# oldest first; literal assignments overwrite prior values, '-' deletes\n"
                "K color=teal labels=long\nL width=fluid labels=icons gutter=auto sidebar=-\n"
                "M color=amber density=tight\nN width=compact gutter=small\n"
                "P labels=full\nQ density=cozy badge=new\nR color=blue ruler=on\n"
            ),
            "dependencies.txt": "M requires L\nN requires K\nQ requires M and P\nR requires N\n",
        },
        {"drop": ["Q", "M", "L"], "set": {"sidebar": "left"}, "remove": ["badge", "density"]},
        {
            "drop": ["Q", "M", "L"],
            "set": {"color": "teal", "labels": "long", "sidebar": "left", "width": "wide"},
            "remove": ["badge", "density", "gutter"],
        },
    )

    yield (
        "proof-reuse",
        "Parallel branches passed different checks. Which results can we count on the "
        "combined tree? Use the evidence policy. Write decision.json as a JSON object with "
        "exactly reuse (object mapping each reusable required suite name to its run ID "
        "string), rerun (array of required suite names without usable proof), and unaffected "
        "(array of all other suite names). Sort arrays lexicographically. Object order is "
        "immaterial.",
        {
            "policy.md": (
                "Each suite covers its root and all transitive inputs. Require a suite if any "
                "covered content stamp differs between base and combined. Reuse only a pass "
                "covering identical stamps to combined for that entire suite, regardless of "
                "other changes. Choose the latest qualifying pass (log is oldest first).\n"
            ),
            "inputs.txt": (
                "cli reads render and parse\nrender reads theme\nparse reads lex\n"
                "export reads parse and theme\nhelp reads copy\n"
            ),
            "suites.csv": (
                "suite,root\nsheet,export\ncolors,render\nmanual,help\n"
                "tokens,lex\nsmoke,cli\nsyntax,parse\n"
            ),
            "trees.csv": (
                "tree,cli,render,parse,theme,lex,export,help,copy\n"
                "base,c,r,p,t,l,e,h,k\nleft,c,r,p,u,l,e,h,x\nright,c,r,p,t,m,e,h,k\n"
                "trial,c,s,p,u,m,e,h,k\ncombined,c,r,p,u,m,e,h,k\n"
            ),
            "runs.csv": (
                "id,tree,suite,result\na,left,colors,pass\nb,right,syntax,pass\nc,left,sheet,pass\n"
                "d,right,tokens,pass\ne,trial,smoke,pass\nf,trial,syntax,pass\ng,trial,sheet,pass\n"
                "h,trial,colors,pass\ni,combined,smoke,canceled\nj,left,syntax,pass\n"
            ),
        },
        {
            "reuse": {"colors": "a", "sheet": "g", "syntax": "f", "tokens": "d"},
            "rerun": ["smoke"], "unaffected": ["manual"],
        },
        {
            "reuse": {"colors": "h", "sheet": "g", "syntax": "f", "tokens": "d"},
            "rerun": ["smoke"], "unaffected": ["manual"],
        },
    )

    yield (
        "split-module",
        "Two workers patched the old reader while upstream split it. Route their edits "
        "to the current files instead of restoring the old module. Follow the port rules. "
        "Write decision.json as a JSON object with exactly port (object mapping each "
        "surviving edit ID to its destination file path string), absorbed, duplicate, "
        "retired, and review (each an array of edit ID strings). Partition all edits once; "
        "sort each array lexicographically. Object order is immaterial.",
        {
            "port.md": (
                "Work by stable symbol, not old path. Classify in this priority order: "
                "retired if removed upstream; absorbed if the current body stamp matches "
                "the proposed one; review if the current stamp differs from the edit's "
                "base. Among remaining edits to a symbol, if proposed stamps differ send "
                "all of them to review. Otherwise port the lowest ID and label the rest "
                "duplicate. Stamps capture the full body, independent of path.\n"
            ),
            "upstream.csv": (
                "symbol,current_path,stamp\nscan,reader/lex.py,s2\nquote,reader/text.py,q1\n"
                "fold,reader/text.py,f3\npeek,reader/lex.py,p1\nopen,reader/io.py,o1\n"
                "close,reader/io.py,c1\nlegacy,REMOVED,-\n"
            ),
            "one.csv": (
                "id,old_path,symbol,base,proposed\nE7,reader.py,quote,q1,q2\nE1,reader.py,scan,s1,s2\n"
                "E3,reader.py,peek,p1,p2\nE4,reader.py,legacy,l1,l2\nE9,reader.py,open,o1,o2\n"
            ),
            "two.csv": (
                "id,old_path,symbol,base,proposed\nE2,reader.py,quote,q1,q2\nE5,reader.py,fold,f1,f2\n"
                "E6,reader.py,peek,p1,p3\nE8,reader.py,close,c1,c2\nE0,reader.py,scan,s1,s2\n"
            ),
        },
        {
            "port": {"E2": "reader/text.py", "E8": "reader/io.py", "E9": "reader/io.py"},
            "absorbed": ["E0", "E1"], "duplicate": ["E7"], "retired": ["E4"], "review": ["E3", "E5", "E6"],
        },
        {
            "port": {
                "E2": "reader/text.py", "E3": "reader/lex.py",
                "E8": "reader/io.py", "E9": "reader/io.py",
            },
            "absorbed": ["E0", "E1"], "duplicate": ["E7"], "retired": ["E4"], "review": ["E5", "E6"],
        },
    )

    yield (
        "queue-refresh",
        "Rebuild the merge queue after several late revisions. Decide what can land "
        "without another worker pass. Write decision.json as a JSON object with exactly "
        "land (array of current revision strings in landing order), refresh, review, and "
        "waiting (arrays of current revision strings sorted lexicographically). Partition "
        "only the current queue revisions according to the gate policy.",
        {
            "gate.md": (
                "Posts are oldest first. The last revision per letter is current. Discard older revisions "
                "and their reviews. Classify current revisions in this priority order: "
                "refresh if any direct dependency pin is neither current nor already "
                "upstream; review if the last verdict on this exact revision is not "
                "approve or is missing. For all others, repeatedly land the lexicographically "
                "first revision whose pins have all landed or are already upstream. "
                "Anything left is waiting. No implicit substitution of newer pins.\n"
            ),
            "upstream.txt": "Already landed: X2, Y1\n",
            "posts.csv": (
                "revision,pins\nA1,X2\nB1,A1\nC1,B1\nD1,Y1\nE1,D1\nF1,G1\n"
                "G1,F1\nH1,X2\nA2,H1\nD2,Y1\nE2,D2\nI1,A2\nJ1,B1\nK1,H1\n"
            ),
            "verdicts.txt": (
                "# oldest first\nA1 approve\nB1 approve\nC1 approve\nD1 approve\nE1 approve\n"
                "F1 approve\nG1 approve\nH1 changes\nA2 approve\nE2 approve\nI1 approve\n"
                "J1 approve\nH1 approve\nK1 approve\nK1 changes\n"
            ),
        },
        {
            "land": ["H1", "A2", "I1"], "refresh": ["B1"], "review": ["D2", "K1"],
            "waiting": ["C1", "E2", "F1", "G1", "J1"],
        },
        {
            "land": ["D2", "E2", "H1", "A2", "I1"], "refresh": ["B1"], "review": ["K1"],
            "waiting": ["C1", "F1", "G1", "J1"],
        },
    )
