/-
  Provider table kernel.

  Twenty-six baked rows. Each row is data: an id plus the axes `Kind`,
  `Auth`, login, catalog, and two bools. The program does not branch per
  brand. Adding a vendor is one constructor here and one line in
  `provider.zig`; the Zig fixture test is the ratchet.

  Not modelled: the live `/models` overlay, the workspace router, or
  Kimi's runtime flip from native OpenAI-wire to Anthropic-wire.
-/

import Graff.Transport
import Graff.Util

namespace Graff.Provider
open Graff.Transport
open Graff.Util

inductive Login where
  | apiKey
  | codegraffDevice
  | codexDevice
  | kimiDevice
  | xaiDevice
  | zaiCli
  | chatgptBrowser
  | anthropicBrowser
  | claudeCli
deriving DecidableEq, Repr, BEq

inductive Catalog where
  | baked
  | codex
  | kimi
  | openai
  | anthropic
deriving DecidableEq, Repr, BEq

structure Row where
  id          : String
  kind        : Kind
  auth        : Auth
  login       : Login := .apiKey
  catalog     : Catalog := .baked
  subLogin    : Bool := false
  takesEffort : Bool := false
deriving Repr, BEq

def specs : List Row :=
  [ { id := "anthropic",  kind := .anthropic, auth := .xApiKey, login := .anthropicBrowser, catalog := .anthropic, subLogin := true }
  , { id := "codegraff",  kind := .openai,    auth := .bearer,  login := .codegraffDevice, catalog := .openai, takesEffort := true }
  , { id := "deepseek",   kind := .openai,    auth := .bearer,  takesEffort := true }
  , { id := "openai",     kind := .responses, auth := .bearer }
  , { id := "google",     kind := .interactions, auth := .googApiKey, catalog := .openai, takesEffort := true }
  , { id := "minimax",    kind := .anthropic, auth := .bearer }
  , { id := "xiaomi",     kind := .openai,    auth := .bearer,  catalog := .openai }
  , { id := "kilo",       kind := .openai,    auth := .bearer }
  , { id := "groq",       kind := .openai,    auth := .bearer }
  , { id := "cerebras",   kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "mistral",    kind := .openai,    auth := .bearer }
  , { id := "kimi",       kind := .openai,    auth := .bearer,  login := .kimiDevice, catalog := .kimi, subLogin := true }
  , { id := "moonshot",   kind := .openai,    auth := .bearer }
  , { id := "xai",        kind := .openai,    auth := .bearer,  login := .xaiDevice, catalog := .openai, subLogin := true }
  , { id := "zai",        kind := .openai,    auth := .bearer,  login := .zaiCli, catalog := .openai, subLogin := true, takesEffort := true }
  , { id := "meta",       kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "vercel",     kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "openrouter", kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "fugu",       kind := .openai,    auth := .bearer }
  , { id := "fireworks",  kind := .openai,    auth := .bearer,  catalog := .openai }
  , { id := "mlx",        kind := .openai,    auth := .bearer }
  , { id := "lmstudio",   kind := .openai,    auth := .bearer }
  , { id := "omlx",       kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "sinter",     kind := .openai,    auth := .bearer,  catalog := .openai, takesEffort := true }
  , { id := "chatgpt-new", kind := .responses, auth := .bearer,  login := .chatgptBrowser, catalog := .openai, subLogin := true }
  , { id := "claude-agent", kind := .anthropic, auth := .bearer, login := .claudeCli, subLogin := true, takesEffort := true }
  , { id := "nanoattention", kind := .openai, auth := .bearer, catalog := .openai, takesEffort := true }
  ]

def ids : List String := specs.map (·.id)

def find (id : String) : Option Row := specs.find? (fun r => r.id == id)

/-- Production gates WS on provider id as well as wire kind (#514): only
the ChatGPT plan (chatgpt-new) and xai actually serve a WebSocket endpoint —
platform OpenAI's Responses wire has none. On the baked table that keeps
chatgpt-new the only WS row (xai's baked kind is openai; its Responses flip
is runtime). `codex` is an alias for chatgpt-new, not a row (ADR 0400).
`codegraff` and OpenAI-platform GPT-6 steering sockets are model/runtime
gates outside this table. -/
def wsCapable (r : Row) : Bool := (r.id == "chatgpt-new" || r.id == "xai") && r.kind == .responses

def responsesCount : Nat := countWhere (fun r => r.kind == .responses) specs

def xApiKeyCount : Nat := countWhere (fun r => r.auth == .xApiKey) specs

def providerRows : Nat := specs.length

theorem provider_cube : providerRows = 27 := by native_decide
theorem responses_vendors : responsesCount = 2 := by native_decide
theorem one_x_api_key : xApiKeyCount = 1 := by native_decide

theorem unique_ids : unique ids = true := by native_decide
theorem only_chatgpt_new_ws_capable :
    (specs.filter wsCapable).map (·.id) = ["chatgpt-new"] := by native_decide
theorem anthropic_not_ws : (find "anthropic").map wsCapable = some false := by native_decide
theorem minimax_is_anthropic_bearer :
    (find "minimax").map (fun r => r.kind == .anthropic && r.auth == .bearer) = some true := by native_decide
theorem xai_no_effort : (find "xai").map (fun r => r.takesEffort) = some false := by native_decide

end Graff.Provider
