/-
  Boot plan kernel (ADR 0381).

  The work graff does between exec and "ready for input", as data: the
  phases, the state each one reads and writes, the phases that run
  concurrently with the rest of boot, and, per entry point, the blocking
  (critical) list and the goal it leads to. `src/boot_plan.zig` holds the
  same table; both render it to `src/test_fixtures/boot_plan.txt`, Zig in a
  unit test and Lean through `Fixtures.lean`, so neither side can change
  without the other. `scripts/check-boot-plan.py` (tier 1) runs the built
  binary with `GRAFF_BOOT_DEBUG=1` and requires the boot marks it prints to
  be exactly the critical list below for each entry point.

  What it proves, for every entry point:
  (a) `readsAfterWriters`: a phase reads a piece of state only after every
      phase that writes it in that entry, and after every concurrent writer
      that started before it was joined. A detached writer has no reader
      after its start, up to ready.
  (b) `criticalIsNeeded`: the blocking list is exactly the phases the goal
      needs, through the read/write graph. Nothing else blocks; nothing
      needed is missing. Adding a phase to the critical path is an edit to
      `critical` (and the fixture), visible in review.
  (c) `criticalOrdered`: the blocking list follows the boot-mark order.
  (d) `concurrencyDisjoint`: while a concurrent phase is live, no other
      phase writes what it reads or touches what it writes, and two live
      concurrent phases share no written state.
  (e) `quietEntries`: `--version`, `--help` and the credential-free ACP loop
      start nothing concurrent; `--version`/`--help` block on `args` only.

  What it assumes (stated, not proved):
  - Each phase's footprint (`reads` / `writes`) is declared by hand from the
    Zig code it names. A footprint that omits real state is not caught here.
  - "Joined before a reader" is what the Zig code does at the named join
    point (an await, or an adopt-if-landed that falls back to a fixed value).

  What it is NOT: a timing claim, a model of the work inside a phase, or a
  proof about the goal phases' own work after ready.
-/

namespace Graff.BootPlan

inductive Phase where
  | args | credentials | client | workspace | registry | settings | companion
  | approvals | prompt | root | session | history
  | cliText | preAuth | replLoop | jsonLoop | acpLoop | firstRequest
  | caWarm | catalogFetch | companionPrewarm | updateRefresh | repoMapPrewarm
  deriving DecidableEq, Repr

inductive Res where
  | flags | keys | http | cwd | updateCache | mcp | settings | companionSlot
  | approvals | prompt | agent | session | history | caBundle | catalogLanding | terminal | repoMap
  deriving DecidableEq, Repr

inductive Kind where
  | critical | goal | joined | detached
  deriving DecidableEq, Repr

inductive Entry where
  | version | help | repl | json | acp | acpPreAuth | oneshot
  deriving DecidableEq, Repr

/-- Boot-mark order. The critical phases are marked in this order. -/
def allPhases : List Phase :=
  [.args, .credentials, .client, .workspace, .registry, .settings, .companion,
   .approvals, .prompt, .root, .session, .history,
   .cliText, .preAuth, .replLoop, .jsonLoop, .acpLoop, .firstRequest,
   .caWarm, .catalogFetch, .companionPrewarm, .updateRefresh, .repoMapPrewarm]

def allEntries : List Entry := [.version, .help, .repl, .json, .acp, .acpPreAuth, .oneshot]

def kind : Phase → Kind
  | .args | .credentials | .client | .workspace | .registry | .settings | .companion
  | .approvals | .prompt | .root | .session | .history => .critical
  | .cliText | .preAuth | .replLoop | .jsonLoop | .acpLoop | .firstRequest => .goal
  | .caWarm | .companionPrewarm | .repoMapPrewarm => .joined
  | .catalogFetch | .updateRefresh => .detached

/-- The `GRAFF_BOOT_DEBUG` label; empty for a phase without a mark. -/
def label : Phase → String
  | .args => "args"
  | .credentials => "credentials/model"
  | .client => "CA warm scheduled"
  | .workspace => "banner"
  | .registry => "MCP registry"
  | .settings => "settings/theme"
  | .companion => "companion"
  | .approvals => "approvals/hooks/fleet"
  | .prompt => "system prompt"
  | .root => "root agent"
  | .session => "session"
  | .history => "input history"
  | _ => ""

def reads : Phase → List Res
  | .args => []
  | .credentials => [.flags]
  | .client => [.flags]
  | .workspace => [.flags, .keys, .updateCache]
  | .registry => [.flags, .cwd]
  | .settings => [.flags, .cwd]
  | .companion => [.settings, .companionSlot]
  | .approvals => [.flags, .cwd]
  | .prompt => [.mcp, .settings, .cwd, .repoMap]
  | .root => [.prompt, .approvals, .mcp, .keys, .http, .cwd]
  | .session => [.agent]
  | .history => []
  | .cliText => [.flags]
  | .preAuth => [.keys]
  | .replLoop | .jsonLoop => [.agent, .session, .history]
  | .acpLoop => [.agent, .session]
  | .firstRequest => [.agent, .session, .caBundle]
  | .caWarm => []
  | .catalogFetch => [.keys]
  | .companionPrewarm => [.flags]
  | .updateRefresh => []
  | .repoMapPrewarm => [.flags, .cwd]

def writes : Phase → List Res
  | .args => [.flags]
  | .credentials => [.keys]
  | .client => [.http]
  | .workspace => [.cwd, .terminal]
  | .registry => [.mcp]
  | .settings => [.settings, .terminal]
  | .companion => [.mcp]
  | .approvals => [.approvals]
  | .prompt => [.prompt]
  | .root => [.agent]
  | .session => [.session]
  | .history => [.history]
  | .cliText | .preAuth => [.terminal]
  | .replLoop | .jsonLoop | .acpLoop | .firstRequest => []
  | .caWarm => [.caBundle]
  | .catalogFetch => [.catalogLanding]
  | .companionPrewarm => [.companionSlot]
  | .updateRefresh => [.updateCache]
  | .repoMapPrewarm => [.repoMap]

/-- A concurrent phase starts when this phase ends. -/
def start : Phase → Option Phase
  | .caWarm => some .client
  | .catalogFetch => some .credentials
  | .companionPrewarm => some .workspace
  | .updateRefresh => some .workspace
  | .repoMapPrewarm => some .workspace
  | _ => none

/-- A joined phase is awaited when this phase begins. -/
def join : Phase → Option Phase
  | .caWarm => some .firstRequest
  | .companionPrewarm => some .companion
  | .repoMapPrewarm => some .prompt
  | _ => none

def goal : Entry → Phase
  | .version | .help => .cliText
  | .repl => .replLoop
  | .json => .jsonLoop
  | .acp => .acpLoop
  | .acpPreAuth => .preAuth
  | .oneshot => .firstRequest

def sessionCritical : List Phase :=
  [.args, .credentials, .client, .workspace, .registry, .settings, .companion,
   .approvals, .prompt, .root, .session]

/-- The line REPL and `--json` also load the input history: the REPL edits
    it, and `--json` rewrites it at exit, so skipping the load would empty it. -/
def lineCritical : List Phase := sessionCritical ++ [.history]

/-- The declared blocking work before each entry point is ready. -/
def critical : Entry → List Phase
  | .version | .help => [.args]
  | .acpPreAuth => [.args, .credentials]
  | .repl | .json => lineCritical
  | .acp | .oneshot => sessionCritical

def concurrent : Entry → List Phase
  | .version | .help | .acpPreAuth => []
  | .repl => [.caWarm, .catalogFetch, .updateRefresh, .repoMapPrewarm]
  | .json | .acp => [.caWarm, .catalogFetch, .repoMapPrewarm]
  | .oneshot => [.caWarm, .catalogFetch, .companionPrewarm, .repoMapPrewarm]

def run (e : Entry) : List Phase := critical e ++ [goal e]

/-! ## Helpers (structural recursion only, so `decide` can evaluate them) -/

def pos (p : Phase) : List Phase → Nat
  | [] => 0
  | q :: rest => if q = p then 0 else pos p rest + 1

def mem (p : Phase) (xs : List Phase) : Bool := xs.any (· == p)

def touches (x : Res) (xs : List Res) : Bool := xs.any (· == x)

def disjoint (a b : List Res) : Bool := a.all (fun x => !touches x b)

/-- `p`'s index in `run e`, or past the end when `p` is not in it. -/
def at_ (e : Entry) (p : Phase) : Nat := pos p (run e)

/-- The window during which concurrent `c` is live: after its start phase,
    up to (not including) its join phase, or to the end of the run. -/
def live (e : Entry) (c : Phase) (i : Nat) : Bool :=
  match start c with
  | none => false
  | some s =>
    let lo := at_ e s
    let hi := match join c with
      | some j => at_ e j
      | none => (run e).length
    decide (lo < i) && decide (i < hi)

/-! ## (a) reads after writers -/

def readOk (e : Entry) (p : Phase) : Bool :=
  let i := at_ e p
  (reads p).all fun x =>
    (run e).all (fun q => !touches x (writes q) || decide (at_ e q < i)) &&
    (concurrent e).all fun c =>
      !touches x (writes c) ||
      match start c, join c with
      | some s, some j => decide (i ≤ at_ e s) ||
          mem s (run e) && mem j (run e) && decide (at_ e s < at_ e j) && decide (at_ e j ≤ i)
      | some s, none => decide (i ≤ at_ e s)
      | _, _ => false

def readsAfterWriters (e : Entry) : Bool := (run e).all (readOk e)

/-! ## (b) the critical list is exactly what the goal needs -/

/-- Critical phases that write something `p` reads. -/
def producers (p : Phase) : List Phase :=
  lineCritical.filter fun q => q != p && (reads p).any fun x => touches x (writes q)

/-- Backward closure from `seed` over `producers`, `fuel` rounds. -/
def closure : Nat → List Phase → List Phase
  | 0, acc => acc
  | n + 1, acc =>
    let next := acc ++ (acc.flatMap producers).filter fun q => !mem q acc
    closure n (next.foldl (fun out q => if mem q out then out else out ++ [q]) [])

def needed (e : Entry) : List Phase :=
  allPhases.filter fun p => kind p == .critical && mem p (closure allPhases.length [goal e])

def criticalIsNeeded (e : Entry) : Bool := critical e == needed e

/-! ## (c) mark order -/

def sorted : List Phase → Bool
  | a :: b :: rest => decide (pos a allPhases < pos b allPhases) && sorted (b :: rest)
  | _ => true

def criticalOrdered (e : Entry) : Bool :=
  sorted (critical e) && (critical e).all (fun p => kind p == .critical)

/-! ## (d) concurrency -/

def concurrentOk (e : Entry) (c : Phase) : Bool :=
  (start c).isSome && (kind c == .joined) == (join c).isSome &&
  (match start c with | some s => mem s (critical e) | none => false) &&
  (run e).zipIdx.all (fun (p, i) =>
    !live e c i || (disjoint (writes p) (reads c ++ writes c) && disjoint (writes c) (reads p))) &&
  (concurrent e).all fun d =>
    d == c || disjoint (writes c) (writes d) && disjoint (writes c) (reads d)

def concurrencyDisjoint (e : Entry) : Bool := (concurrent e).all (concurrentOk e)

/-! ## (e) entry points that need nothing concurrent -/

def quietEntries : Bool :=
  [Entry.version, .help, .acpPreAuth].all (fun e => (concurrent e).isEmpty) &&
  critical .version == [.args] && critical .help == [.args]

/-! ## Theorems -/

theorem reads_after_writers : allEntries.all readsAfterWriters = true := by decide
theorem critical_is_needed : allEntries.all criticalIsNeeded = true := by decide
theorem critical_ordered : allEntries.all criticalOrdered = true := by decide
theorem concurrency_disjoint : allEntries.all concurrencyDisjoint = true := by decide
theorem quiet_entries : quietEntries = true := by decide

/-- The line REPL and `--json` block on twelve marked phases, ACP and `-p`
    on eleven, the version and help paths on one. A change to any of these
    numbers is a change to this file. -/
theorem critical_sizes :
    (allEntries.map fun e => (critical e).length) = [1, 1, 12, 12, 11, 2, 11] := by decide

/-! ## Fixture -/

def Phase.name : Phase → String
  | .args => "args" | .credentials => "credentials" | .client => "client"
  | .workspace => "workspace" | .registry => "registry" | .settings => "settings"
  | .companion => "companion" | .approvals => "approvals" | .prompt => "prompt"
  | .root => "root" | .session => "session" | .history => "history" | .cliText => "cli_text"
  | .preAuth => "pre_auth" | .replLoop => "repl_loop" | .jsonLoop => "json_loop"
  | .acpLoop => "acp_loop" | .firstRequest => "first_request" | .caWarm => "ca_warm"
  | .catalogFetch => "catalog_fetch" | .companionPrewarm => "companion_prewarm"
  | .updateRefresh => "update_refresh"
  | .repoMapPrewarm => "repo_map_prewarm"

def Res.name : Res → String
  | .flags => "flags" | .keys => "keys" | .http => "http" | .cwd => "cwd"
  | .updateCache => "update_cache" | .mcp => "mcp" | .settings => "settings"
  | .companionSlot => "companion_slot" | .approvals => "approvals" | .prompt => "prompt"
  | .agent => "agent" | .session => "session" | .history => "history" | .caBundle => "ca_bundle"
  | .catalogLanding => "catalog_landing" | .terminal => "terminal" | .repoMap => "repo_map"

def Kind.name : Kind → String
  | .critical => "critical" | .goal => "goal" | .joined => "joined" | .detached => "detached"

def Entry.name : Entry → String
  | .version => "version" | .help => "help" | .repl => "repl" | .json => "json"
  | .acp => "acp" | .acpPreAuth => "acp_pre_auth" | .oneshot => "oneshot"

def csv (xs : List String) : String := if xs.isEmpty then "-" else ",".intercalate xs

def phaseLine (p : Phase) : String :=
  let base := s!"phase {p.name} {(kind p).name} reads={csv ((reads p).map Res.name)} writes={csv ((writes p).map Res.name)}"
  let s := match start p with | some q => s!" start={q.name}" | none => ""
  let j := match join p with | some q => s!" join={q.name}" | none => ""
  let m := if label p == "" then "" else s!" mark={label p}"
  base ++ s ++ j ++ m ++ "\n"

def entryLine (e : Entry) : String :=
  s!"entry {e.name} goal={(goal e).name} critical={csv ((critical e).map Phase.name)} concurrent={csv ((concurrent e).map Phase.name)}\n"

def table : String :=
  "# boot plan: generated by lean-proofs/Graff/BootPlan.lean and src/boot_plan.zig\n" ++
  String.join (allPhases.map phaseLine) ++ String.join (allEntries.map entryLine)

end Graff.BootPlan
