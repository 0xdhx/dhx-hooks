#!/usr/bin/env bash
# tests/probes/lib/cb-synthetic-build.sh — synthetic Claude Code executables for the circuit-breaker
# monitor (scripts/verify-cc-circuit-breakers.sh): `cb_synthetic_build` and the fixture constants it
# builds from. Sourced, never executed.
#
# NOT named `mk`: the probe fixture-builder lint (scripts/verify-hook-patterns.sh) merges every lib's
# functions into every probe's helper table, and four probes call a `mk` of their own (or none) as
# `X=$(mk …)`; a lib `mk` made the lint misplace those calls (2026-11-26). The wiring probe keeps its
# local name with a one-line `mk` wrapper.
#
# Moved here on 2026-11-26 from tests/probes/probe-cc-circuit-breakers-wiring.sh (verbatim but for the
# function's name), so the
# posture watch's probe (tests/probes/probe-posture-watch.sh) drives the REAL monitor on the same
# synthetic builds instead of a copy of them. A change to a constant here moves both probes.
# Callers: probe-cc-circuit-breakers-wiring.sh (section B, every cell), probe-posture-watch.sh
# (the cc-circuit-breakers check's cells).
# A synthetic "binary": the three anchored regions in a plausible minified shape. The reducer
# text is a faithful abridgement of the real one (same literal/property sequence order).
# Since 2.1.300 the reducer calls the bypass predicate as a one-statement helper; mk builds that
# shape (helper = the 2.1.300 `het`, verbatim) unless its 7th argument is INLINE (the <= 2.1.296
# shape, the predicate inline in the reducer) or another helper declaration.
cb_synthetic_build() {  # cb_synthetic_build <path> <registry-entries> <generic-decisionReason> [reducer-extra-before-allow] [callers] [resolver] [helper|INLINE]
  local p=$1 reg=$2 gen=$3 extra=${4:-} callers=${5:-$CALLERS_NOW} resolver=${6:-$RESOLVER_NOW} helper=${7:-$HELPER_NOW} site
  if [ "$helper" = INLINE ]; then site=$INLINE_PRED; helper=''; else site='het(e,r,F,B)'; fi
  {
    printf 'PADDING%.0s' $(seq 1 40); printf '\n'
    [ -z "$helper" ] || printf '%s\n' "$helper"
    printf '%s\n' "${BYPASS_CALLEES:-$BYPASS_CALLEES_NOW}"
    printf 'var Pse=`x`,Lur={%s,...{}};function EUe(e){return e.circuitBreaker!==void 0&&Lur[e.circuitBreaker]?.bypassImmune===!0}\n' "$reg"
    printf '%s\n' "${HELPERS:-$HELPERS_NOW}"
    printf 'function inner(e,n,r,o){let v={behavior:"passthrough",message:ql(e.name)};try{let F=e.inputSchema.parse(n);v=await e.checkPermissions(F,r)}catch(F){}if(v?.behavior==="deny")return v;if(!Hzt(e)&&e.requiresUserInteraction?.())return{behavior:"ask",message:ql(e.name),decisionReason:{type:"other",reason:"requiresUserInteraction"}};return null}\n'
    printf 'async function Rfo(e,n,r,o){let k0=Pz(e);if(k0)return k0;let v={behavior:"passthrough",message:ql(e.name)};try{let me=e.inputSchema.parse(n);v=await e.checkPermissions(me,r)}catch(me){}if(v?.behavior==="deny")return v;let x=tE(d,e,n,"ask");if(x)return{behavior:"ask",decisionReason:{type:"rule",rule:x},message:ql(e.name)};if(e.requiresUserInteraction?.())return v?.behavior==="ask"?v:{behavior:"ask",message:ql(e.name),decisionReason:{type:"other",reason:"requiresUserInteraction"}};if(e.mcpInfo?.effectiveMaxPermission==="ask"){return{behavior:"ask"}}let ae=Gl(e,v);if(ae)return ae;let ag=Gm(e,v);if(ag)return ag;let af=Wj(e,v);if(af)return af;%slet F=fe(r),B=_x(e,F),U=%s;let Oe=v?.behavior==="ask"&&B==="bypassPermissions"&&I6("PermissionRequest")==="none";if(v?.behavior==="ask"&&(Ka(v.decisionReason,Oe?Gur:F2)||v.decisionReason?.type==="sandboxOverride"))return v;if(U)return{behavior:"allow",updatedInput:vdn(v,n),decisionReason:{type:"mode",mode:B}};}\n' "$extra" "$site"
    printf 'function grepBranch(e){return{behavior:"ask",message:`${e} reads a file`,decisionReason:{%s}}}\n' "$gen"
    printf '%s\n' "$callers"
    printf '%s\n' "$resolver"
    printf '%s\n' "${READERS:-$READERS_NOW}"
    printf 'TRAILER%.0s' $(seq 1 40); printf '\n'
  } > "$p"
}
# The 2.1.288 caller shape, abridged: four sites pass {crashIsObjection:!0} to the INNER rule
# checker (OP: two artifact-comment autoreact probes, the autoreact gate, the forwarded-machine
# refusal), three functions read the option (OP, its sibling, and the outer reducer's new catch
# branch), the main path calls the outer reducer b3t with 5 arguments and the wrapper nOo
# forwards its 4th argument as b3t's 6th with no caller passing it. Per copy: set=4 read=3.
CALLERS_NOW='async function OP(e,n,r,s){try{}catch(S){if(w===void 0&&s?.crashIsObjection===!0)return{behavior:"ask"}}}async function k3t(e,n,r,w,s){if(s?.crashIsObjection===!0&&eC(e)===void 0)return{behavior:"ask"}}function hit(){if(h?.crashIsObjection===!0&&!V)return{behavior:"ask",decisionReason:{type:"other",reason:"permission_check_crashed"}}}async function A1(){if(await OP(i,r,{...s,toolUseId:h},{crashIsObjection:!0})!==null||!v())return S()}async function A2(){return await OP(r,{action:"reply",url:t,thread_id:n.id,text:""},i,{crashIsObjection:!0})===null}async function A3(){let S=await OP(t,s,{...n,toolUseId:g},{crashIsObjection:!0})}async function A4(){let O=await OP(e,n,WSe(s,[gi]),{crashIsObjection:!0})}function nOo(e,n,r,s){return b3t(e,n,r,void 0,_j,s)}async function main(){let Se=await b3t(e,n,B,S,be),Ce=Lbn(B.session,e.name);return nOo(B,h,K)}'
# The 2.1.312 effective-mode resolver and the override helper it split out, verbatim: four
# bypass-exclusion terms; the per-server override read now lives in `xns`, after the resolver.
RESOLVER_NOW='function Lc(e,n){let r=xns(e,n),s=n.mode==="bypassPermissions"||n.mode==="auto"||lL(n.mode,n.isBypassPermissionsModeAvailable);if(typeof r==="string"&&s)return r;if(s&&(Gg(e?.mcpInfo)||Bie(e?.mcpInfo)||e?.excludedFromModeBypassAllow?.()===!0||Kg(e?.mcpInfo)&&n.chromeClassifierFloorEnabled===!0))return n.canAutoClassifierRun===!0?"auto":"default";return n.mode}function xns(e,n){let r=e?.mcpInfo?.serverName;return r!==void 0&&n.mcpPermissionModeOverrides!==void 0?$r(n.mcpPermissionModeOverrides,r):void 0}'
# The 2.1.312 flag-table readers, verbatim but for the table's name: the category helper, the
# bypass-immune reader and the new not-waivable one the reducer picks between (`Oe?Gur:F2`).
READERS_NOW='function d(e){return[...e.circuitBreaker!==void 0?[e.circuitBreaker]:[],...e.also??[]]}function F2(e){return d(e).some((o)=>Lur[o]?.bypassImmune===!0)}function Gur(e){return d(e).some((o)=>{let s=Lur[o];return s?.bypassImmune===!0&&!s.waivableInBypass})}'
REG6='dangerousRemoval:{bypassImmune:!0,classifierRouted:!0},backgroundOperator:{bypassImmune:!1,classifierRouted:!0},suspiciousWindowsPath:{bypassImmune:!1,classifierRouted:!0},isolatePeerMachines:{bypassImmune:!0,classifierRouted:!1},restrictedMode:{bypassImmune:!0,classifierRouted:!1},outsideReadsBlocked:{bypassImmune:!0,classifierRouted:!1}'
GEN_OTHER='type:"other",reason:"Compound command contains cd",bashMissKind:"cd-compound-read"'
# The bypass predicate. INLINE_PRED is the <= 2.1.296 shape as the synthetic reducer abridges it;
# HELPER_P is the 2.1.300 predicate verbatim and HELPER_NOW its helper, `het`, verbatim.
INLINE_PRED='(B==="bypassPermissions"||XV(B,F.isBypassPermissionsModeAvailable)&&r.forRemoteExecution!==!0)&&e.excludedFromModeBypassAllow?.()!==!0&&!gre(e.name)'
HELPER_P='(s==="bypassPermissions"||CL(s,r.isBypassPermissionsModeAvailable)&&n.forRemoteExecution!==!0)&&e.excludedFromModeBypassAllow?.()!==!0&&!Qse(e.name)'
HELPER_NOW="function het(e,n,r,s){return${HELPER_P}}"
# Check 6 follows the calls the bypass helper makes, and the calls each caller makes in the expression
# that consumes the helper's answer (2026-11-25), so every synthetic build declares each function they
# call: CL/Qse (2.1.300's mode and name tests), YD/ome (2.1.316's), eN/tae and Z1/K7 (the same bodies
# under a minifier rename), W7 (T24's new term) and h (T31b's negating call).
BYPASS_CALLEES_NOW='function CL(e,n){return n===!0&&e==="auto"}function Qse(e){return e==="Chrome"}function YD(e,n){return n===!0&&e==="auto"}function ome(e){return e==="Chrome"}function eN(e,n){return n===!0&&e==="auto"}function tae(e){return e==="Chrome"}function Z1(e,n){return n===!0&&e==="auto"}function K7(e){return e==="Chrome"}function W7(e){return e?.serverName==="x"}function h(e){return e}'
# Check 10's helpers (2026-11-21): a declaration for every function the synthetic reducer calls, so the
# helper check resolves each one. Gl is the 2.1.329 org-limit ask helper's shape (`let ae=wjo(e,z);if(ae)
# return ae`), Gm its byte-identical twin at a second site, Wj a wrapper whose result is a decision (so
# check 10 follows it one level further, to Vq) beside an unused wrapper W2 of identical text over Vr, Pz
# the pre-check part's early return, I6 a function only a condition uses. ql carries a regex right after
# a for-of binding (the 2.1.330 shape the lexer read as division until 2026-11-21).
HELPERS_NOW='function ql(e){let f=0;for(let k of/^[ \t]*/.exec(e)[0])f++;return`${e} needs approval`}function tE(e,n,r,s){return null}function fe(e){return e}function _x(e,n){return n.mode}function Ka(e,n){return e!==void 0&&n(e)}function I6(e){return"none"}function XV(e,n){return n===!0&&e==="auto"}function gre(e){return e==="Chrome"}function Pz(e){return e.preDecision??null}function Gl(e,n){if(n?.behavior==="ask"&&n.orgLimit!==void 0)return n;return null}function Gm(e,n){if(n?.behavior==="ask"&&n.orgLimit!==void 0)return n;return null}function Wj(e,n){return Vq(e,n)}function W2(e,n){return Vr(e,n)}function Vq(e,n){return n?.behavior==="ask"&&n.sandboxOverride?n:null}function Vr(e,n){return{behavior:"ask",message:"rerouted"}}'
