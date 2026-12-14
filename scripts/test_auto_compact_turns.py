#!/usr/bin/env python3
"""Offline production-extracted 95-wire-model-item compaction regression.

No network, app launch, standard UserDefaults writes, or git mutation.
Static contracts prove wiring; Swift assertions execute extracted production.
Compilation failures never count as behavioral mutation detections.
"""
import argparse
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CHAT = "src/ios/Views/Chat/AIChatView/"
PATHS = {
    "error": "src/ios/Providers/LLMError.swift",
    "policy": "src/ios/Agent/Chat/ContextPolicy.swift",
    "vm": "src/ios/Agent/Chat/AIChatViewModel.swift",
    "loop": "src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift",
    "compact": "src/ios/Agent/Chat/AIChatViewModel+Compaction.swift",
    "persist": "src/ios/Agent/Chat/AIChatViewModel+Persistence.swift",
    "sse": "src/ios/Agent/Chat/AIChatViewModel+SSEStream.swift",
    "fallback": "src/ios/Agent/Chat/AIChatViewModel+Fallback.swift",
    "message": "src/ios/Providers/AgentProvider.swift",
    "openai": "src/ios/Providers/OpenAI/OpenAIAgentProvider.swift",
    "toolbar": CHAT + "Toolbar/ChatToolbarHost.swift",
    "view": CHAT + "AIChatView.swift",
    "menu": CHAT + "AIChatView+TrailingMenu.swift",
    "navigation": CHAT + "AIChatView+NavigationTitle.swift",
    "strings": "src/ios/Localizable.xcstrings",
}
TITLE = "Auto-Compact Before 100 Turns"

# Standalone harnesses extract RateLimitInfo verbatim. Only the app
# bundle is absent: mirror AppLocalized's literal overload and use its key.
LOCALIZATION_ADAPTER = '''func AppLocalized(_ key: StaticString, comment: StaticString? = nil) -> String {
    key.description
}
'''
# Base 97bba64: cache identity is deliberately NOT reset by this feature.
ORIGINAL_CACHE_HASH = "a7a98e346d819ef3528d7b1be5d2309833123aab090e928ba18f652f47021a1e"

@lru_cache(maxsize=512)
def mask(source, strings=True):
    """Position-preserving Swift comments/strings mask, including interpolation.

    Handles nested block comments, raw and multiline strings. Interpolation is
    skipped recursively so embedded quoted strings cannot expose fake braces.
    This is a delimiter scanner, NOT a Swift parser or compiler.
    """
    out = list(source)
    n = len(source)

    def erase(a, b):
        out[a:b] = re.sub(r'[^\n]', ' ', source[a:b])

    def token(i):
        start = i
        if source.startswith("//", i):
            end = source.find("\n", i)
            end = n if end < 0 else end
            erase(i, end)
            return end
        if source.startswith("/*", i):
            i, depth = i + 2, 1
            while i < n and depth:
                if source.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif source.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            if depth:
                raise ValueError("unterminated block comment")
            erase(start, i)
            return i
        m = re.compile(r'(\#*)("""|")').match(source, i)
        if not m:
            return i + 1
        hashes, quote = m.groups()
        i += len(m.group())
        close, escape = quote + hashes, "\\" + hashes
        while i < n:
            close_at = source.find(close, i)
            escape_at = source.find(escape, i)
            candidates = [at for at in (close_at, escape_at) if at >= 0]
            if not candidates:
                break
            i = min(candidates)
            if source.startswith(close, i):
                i += len(close)
                if strings:
                    erase(start, i)
                return i
            if source.startswith(escape + "(", i):
                i, depth = i + len(escape) + 1, 1
                while i < n and depth:
                    event = re.compile(r'[()]|//|/\*|\#*"').search(source, i)
                    if event is None:
                        break
                    i = event.start()
                    if source[i] == "(":
                        depth, i = depth + 1, i + 1
                    elif source[i] == ")":
                        depth, i = depth - 1, i + 1
                    else:
                        i = token(i)
                if depth:
                    raise ValueError("unterminated interpolation")
            elif source.startswith(escape, i):
                i += len(escape) + 1
            else:
                i += 1
        raise ValueError("unterminated string")

    # Jump directly between lexical tokens. Walking every ordinary source
    # character through regex compilation made large-loop mutations quadratic
    # in practice on iSH. Preserve offsets, nested comments and interpolation.
    starts = re.compile(r'//|/\*|\#*"')
    i = 0
    while i < n:
        hit = starts.search(source, i)
        if hit is None:
            break
        i = token(hit.start())
    return "".join(out)


def end_delimiter(code, start):
    pairs = {"}": "{", ")": "(", "]": "["}
    if code[start] not in "{([":
        raise ValueError("not an opening delimiter")
    stack = []
    for hit in re.finditer(r'[{}()\[\]]', code[start:]):
        i = start + hit.start()
        ch = hit.group()
        if ch in "{([":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack.pop() != pairs[ch]:
                raise ValueError("mismatched delimiter")
            if not stack:
                return i + 1
    raise ValueError("truncated declaration")


@lru_cache(maxsize=512)
def declaration(source, needle):
    code = mask(source)
    hits = list(re.finditer(re.escape(needle), code))
    if len(hits) != 1:
        raise ValueError(f"expected one declaration {needle!r}, found {len(hits)}")
    start = hits[0].start()
    # Search FROM match start, never match.end(): needle may contain '{'.
    opening = code.find("{", start)
    if opening < 0:
        raise ValueError("missing declaration body: " + needle)
    end = end_delimiter(code, opening)
    result = source[start:end]
    if not result.endswith("}") or end_delimiter(mask(result), opening - start) != len(result):
        raise ValueError("incomplete extraction: " + needle)
    return result


def parser_tests():
    cases = [
        'enum E { static let a = "}"; func f() { if true { } } }',
        'struct E { /* { /* } */ } */ let a = #"}"# }',
        'struct E { let a = "\\(f("}"))"; let b = """{\n}""" }',
    ]
    for source in cases:
        needle = source[:source.index("{") + 1]
        assert declaration(source + "\nstruct Tail {}", needle) == source
    for broken in ('struct E {', 'struct E { let a = "x', 'struct E { ] }'):
        try:
            declaration(broken, "struct E")
        except ValueError:
            continue
        raise AssertionError("accepted malformed extraction")
    print("PASS extractor self-tests: 6 (including needle containing opening brace)")


@lru_cache(maxsize=512)
def compact(source):
    return re.sub(r"\s+", "", mask(source, strings=False))


def action(source, title):
    clean, code = mask(source, strings=False), mask(source)
    pattern = r'UIAction\s*\(\s*title:\s*AppLocalized\("' + re.escape(title) + r'"\)'
    hits = list(re.finditer(pattern, clean))
    if len(hits) != 1:
        raise ValueError("expected one UIAction: " + title)
    start = hits[0].start()
    args_end = end_delimiter(code, code.index("(", start))
    opening = code.index("{", args_end)
    return source[start:end_delimiter(code, opening)], start


def run_swift(compiler, source, directory):
    directory.mkdir(parents=True, exist_ok=True)
    main, binary = directory / "main.swift", directory / "regression"
    main.write_text(source)
    compiled = subprocess.run([compiler, str(main), "-o", str(binary)], capture_output=True, text=True, timeout=180)
    (directory / "compile.log").write_text(compiled.stdout + compiled.stderr)
    if compiled.returncode:
        return "compile-failed", compiled.stdout + compiled.stderr
    ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
    (directory / "runtime.log").write_text(ran.stdout + ran.stderr)
    return ("passed" if ran.returncode == 0 else "runtime-failed"), ran.stdout + ran.stderr



def extract(s):
    native = declaration(s["toolbar"], "struct ChatTrailingMenuButton:")
    return {
        "TOKEN_POLICY": declaration(s["policy"], "struct ContextPolicy"),
        "RATE_LIMIT": declaration(s["error"], "struct RateLimitInfo:"),
        "WIRE_IDS": s["message"][s["message"].index("// BEGIN WireToolId"):s["message"].index("// END WireToolId")],
        "CACHE_AZURE": declaration(s["openai"], "static func azureSharesPromptCacheKey("),
        "CACHE_GATE": declaration(s["openai"], "static func sendsPromptCacheKey("),
        "CACHE_KEY": declaration(s["openai"], "static func promptCacheKey("),
        "ERROR": declaration(s["error"], "enum LLMError:"),
        "PREFLIGHT": declaration(s["error"], "struct ModelTurnPreflightError:"),
        "SSE_ERROR": declaration(s["openai"], "private static func streamingProviderError("),
        "CANCEL_CHECK": declaration(s["fallback"], "private func checkStreamCancellation("),
        "PROVIDER_COUNT": declaration(s["openai"], "func modelTurnCount("),
        "POLICY": declaration(s["policy"], "enum AutoCompactTurnPolicy"),
        "MESSAGE": declaration(s["message"], "struct AgentMessage:"),
        "PART": declaration(s["message"], "enum AgentContentPart:"),
        "REASONING": declaration(s["message"], "struct ReasoningEcho:"),
        "ACCESSOR": declaration(s["vm"], "var autoCompactBefore100TurnsEnabled:"),
        "CONVERT": declaration(s["openai"], "func convertMessagesResponsesAPI("),
        "SANITIZE": declaration(s["openai"], "static func sanitizeResponsesToolPairing("),
        "SPLIT_ID": declaration(s["openai"], "private static func splitResponsesAPIIds("),
        "CAP_ID": declaration(s["openai"], "private static func capResponsesId("),
        "CACHE_ALLOW": declaration(s["openai"], "static func shouldSendPromptCacheKey("),
        "CACHE_DERIVE": declaration(s["openai"], "private static func derivePromptCacheKey("),
        "CACHE_HASH": declaration(s["openai"], "private static func cacheKey("),
        "TOOLBAR_KEY": declaration(s["toolbar"], "struct ChatToolbarKey:"),
        "NATIVE_KEY": declaration(native, "struct Key:"),
        # [T-chat-menu-auto-compact-sheet] The switch moved into the settings
        # page; its commit closure is the piece that must stay preference-only.
        "TOGGLE": declaration(s["view"], "onToggleBefore100Turns:").split(":", 1)[1].strip(),
    }


def key_factory(source, type_name, name):
    fields = re.findall(r"\blet\s+(\w+)\s*:\s*([\w?]+)", mask(source))
    values = {"Bool": "false", "Int": "0", "SpeedTier": ".standard", "NavTitleKey": "NavTitleKey()"}
    args = [key + ": " + ("enabled" if key == "autoCompactBefore100TurnsEnabled" else values[kind])
            for key, kind in fields]
    return "func " + name + "(_ enabled: Bool) -> " + type_name + " { " + type_name + "(" + ", ".join(args) + ") }\n"


def build_swift(s):
    p = extract(s)
    p["FACTORIES"] = key_factory(p["TOOLBAR_KEY"], "ChatToolbarKey", "toolbarKey") + key_factory(p["NATIVE_KEY"], "NativeMenu.Key", "nativeKey")
    p["LOCALIZATION"] = LOCALIZATION_ADAPTER
    p["ERROR_ASSERTIONS"] = error_assertions(s)
    p["RECOVERY_ASSERTIONS"] = recovery_assertions(s)
    template = (Path(__file__).parent / "fixtures/AutoCompactTurnsRegression.swift").read_text()
    for key, value in p.items():
        marker = "/*@@" + key + "@@*/"
        if template.count(marker) != 1:
            raise ValueError("missing/duplicate fixture marker " + key)
        template = template.replace(marker, value)
    if "/*@@" in template or not all(value in template for value in p.values()):
        raise ValueError("incomplete or altered production extraction")
    return template


def contracts(s, only=None):
    results = {}
    def check(name, fn):
        if only is not None and name != only:
            return
        try:
            results[name] = bool(fn())
        except (ValueError, KeyError, IndexError, TypeError, AttributeError):
            results[name] = False
    def d(key, needle): return declaration(s[key], needle)
    def c(key, needle): return compact(d(key, needle))
    def policy(): return d("policy", "enum AutoCompactTurnPolicy")
    def native(): return d("toolbar", "struct ChatTrailingMenuButton:")
    def fallback(): return d("toolbar", "struct ChatTrailingMenu:")
    def field(text): return bool(re.search(r"\blet\s+autoCompactBefore100TurnsEnabled\s*:\s*Bool\b", mask(text)))
    check("extraction.complete", lambda: len(extract(s)) == 26 and all(name in extract(s)['WIRE_IDS'] for name in (
        'struct ResponsesWireIds', 'func hashedWireToolId(', 'func isWireToolIdScalar(', 'let wireToolIdMaxLength = 40')))
    check("preference.independent-key", lambda: 'settingsKey="autoCompactBefore100Turns"' in compact(policy()))
    check("preference.default-on-nonmutating", lambda: compact(declaration(policy(), "static func isEnabled(")) == 'staticfuncisEnabled(defaults:UserDefaults=.standard)->Bool{defaults.object(forKey:settingsKey)==nil||defaults.bool(forKey:settingsKey)}')
    check("preference.injectable", lambda: 'defaults:UserDefaults=.standard' in compact(policy()))
    check("preference.fixed-95", lambda: 'triggerTurns=95' in compact(policy()))
    check("preference.old-key-off-preserved", lambda:
          'staticletautoCompactKey="autoCompactOnThreshold"' in compact(s["vm"])
          and c("vm", "var autoCompactEnabled:") == (
              'varautoCompactEnabled:Bool=UserDefaults.standard.bool(forKey:AIChatViewModel.autoCompactKey)'
              '{didSet{guardautoCompactEnabled!=oldValueelse{return}'
              'UserDefaults.standard.set(autoCompactEnabled,forKey:Self.autoCompactKey)}}')
          and c("vm", "var autoCompactSetting:") == 'varautoCompactSetting:Bool{UserDefaults.standard.bool(forKey:Self.autoCompactKey)}')
    check("vm.live-accessor", lambda: 'get{' in c("vm", "var autoCompactBefore100TurnsEnabled:") and 'set{' in c("vm", "var autoCompactBefore100TurnsEnabled:") and 'AutoCompactTurnPolicy' in c("vm", "var autoCompactBefore100TurnsEnabled:") and '@PublishedvarautoCompactBefore100TurnsEnabled' not in compact(s["vm"]))
    check("policy.trigger-independent-of-token-policy", lambda: 'enabled&&' in compact(declaration(policy(), "static func shouldCompact(")) and '>=triggerTurns' in compact(declaration(policy(), "static func shouldCompact(")))
    check("policy.progress-requires-new-marker-and-under-threshold", lambda: all(x in compact(declaration(policy(), "static func madeProgress(before: Int, after: Int, markerBefore: String?, markerAfter: String?)")) for x in ['markerAfter', 'markerBefore', 'after<before', 'after<triggerTurns']))
    check("cache.no-epoch-metadata", lambda: 'compactionEpoch' not in mask(s["message"]) and 'compactionEpoch' not in mask(s["openai"]))
    check("cache.original-key-function-unchanged", lambda: hashlib.sha256(d("openai", "private static func derivePromptCacheKey(").encode()).hexdigest() == ORIGINAL_CACHE_HASH)
    check("cache.no-user-summary-parser-or-random", lambda: not any(x in c("openai", "private static func derivePromptCacheKey(") for x in ['UUID(', 'contains("summary', 'range(', 'regularExpression']))
    check("cache.allowlist-preserved", lambda: c("openai", "static func shouldSendPromptCacheKey(") == 'staticfuncshouldSendPromptCacheKey(forprovider:OpenAIProvider)->Bool{ifprovider.customBaseURL==nil&&!provider.isAzure{returntrue}returnprovider.forceResponsesAPI}')
    # 1.16 routes both requests through the same narrow Azure exception.
    def cache_wiring():
        wire = ('ifSelf.sendsPromptCacheKey(for:provider,modelId:model.id){'
                'body["prompt_cache_key"]=Self.promptCacheKey(for:provider,modelId:model.id,'
                'systemPrompt:systemPrompt,messages:messages)}')
        return (compact(s['openai']).count('body["prompt_cache_key"]=') == 2 and
                all(c('openai', name).count(wire) == 1 for name in (
                    'private func streamChatCompletions(', 'private func streamResponsesAPI(')))
    check("cache.actual-wire-assignment-gated", cache_wiring)
    check("cache.effective-allowlist", lambda:
          c('openai', 'static func sendsPromptCacheKey(').endswith(
              '{shouldSendPromptCacheKey(for:provider)||azureSharesPromptCacheKey(isAzure:provider.isAzure,modelId:modelId)}')
          and 'guardisAzureelse{returnfalse}' in c('openai', 'static func azureSharesPromptCacheKey(')
          and c('openai', 'static func promptCacheKey(').endswith(
              r'{ifazureSharesPromptCacheKey(isAzure:provider.isAzure,modelId:modelId){returncacheKey(hashing:"azure-prefix|\(modelId)|\(systemPrompt??"")")}returnderivePromptCacheKey(from:messages)}'))
    check("cache.no-new-body-or-header-fields", lambda: hashlib.sha256(repr(re.findall(r'(?:body|headers)\s*\[\s*"([^"]+)"\s*\]|forHTTPHeaderField:\s*"([^"]+)"', mask(s["openai"], strings=False))).encode()).hexdigest() == 'c3e54b38f0863cd698576d04afb475e5e8c7ce9a0d7782bef8e223a96136bf8e')
    check("cache.no-wire-epoch-field", lambda: not re.search(r'(?:body|headers)\s*\[\s*"(?:compactionEpoch|compaction_epoch|session_id|conversation_id)"\s*\]', mask(s["openai"], strings=False)))
    check("view.app-storage-default-on", lambda: bool(re.search(r'@AppStorage\(AutoCompactTurnPolicy\.settingsKey,\s*store:\s*\.standard\)\s+(?:(?:private|public)\s+)?var\s+autoCompactBefore100TurnsEnabled\s*(?::\s*Bool)?\s*=\s*true', mask(s["view"]))))
    check("menu.outer-key", lambda: field(d("toolbar", "struct ChatToolbarKey:")))
    check("menu.native-key", lambda: field(declaration(native(), "struct Key:")))
    check("menu.native-key-propagates", lambda: 'autoCompactBefore100TurnsEnabled:autoCompactBefore100TurnsEnabled' in compact(declaration(native(), "var key:")))
    check("menu.navigation-key-propagates", lambda: 'autoCompactBefore100TurnsEnabled:autoCompactBefore100TurnsEnabled' in c("navigation", "var chatToolbarKey:"))
    check("menu.observed-value-propagates", lambda: 'autoCompactBefore100TurnsEnabled:autoCompactBefore100TurnsEnabled' in c("menu", "var trailingMenuButton:"))
    check("menu.toggle-preference-only",
          lambda: c("view", "onToggleBefore100Turns:") == 'onToggleBefore100Turns:{vm.autoCompactBefore100TurnsEnabled=$0}')
    check("menu.sheet-mirrors-then-commits",
          lambda: 'set:{newValueinbefore100Turns=newValueonToggleBefore100Turns(newValue)}'
              in compact(declaration(s["menu"], 'private struct CustomCompactRoundsSheet:')))
    # [T-chat-menu-auto-compact-sheet] The chat menu no longer hosts the
    # toggle: one "Auto-Compact" row opens a settings page that owns it.
    check("menu.toggle-not-in-chat-menu",
          lambda: not re.search(r'UIMenu\(title:\s*AppLocalized\("Auto-Compact"\)',
                                mask(native(), strings=False))
          and TITLE not in mask(native()))
    check("menu.sheet-takes-live-values", lambda: 'currentBefore100Turns:{vm.autoCompactBefore100TurnsEnabled}' in compact(s["view"])
        and 'onToggleBefore100Turns:{vm.autoCompactBefore100TurnsEnabled=$0}' in compact(s["view"]))
    check("menu.sheet-toggle-applies-immediately", lambda: 'onToggleBefore100Turns(newValue)' in compact(declaration(s["menu"], 'private struct CustomCompactRoundsSheet:'))
        and 'saveToggle' not in compact(declaration(s["menu"], 'private struct CustomCompactRoundsSheet:')))
    check("menu.fallback-equality", lambda: 'lhs.autoCompactBefore100TurnsEnabled==rhs.autoCompactBefore100TurnsEnabled' in compact(declaration(fallback(), "static func ==")))
    # The SwiftUI fallback menu has no toggle either; the shared settings page
    # reads the value live and applies the switch on tap.
    check("menu.fallback-binding",
          lambda: 'Button{onCustomCompactRounds()}' in compact(fallback())
          and 'Toggle(isOn:Binding(get:{autoCompactBefore100TurnsEnabled}'
              not in compact(fallback())
          and 'get:{before100Turns},set:{newValueinbefore100Turns=newValueonToggleBefore100Turns(newValue)}'
              in compact(declaration(s["menu"], 'private struct CustomCompactRoundsSheet:')))
    check("menu.native-refreshes-parent-before-key", lambda: bool(re.search(r'context\.coordinator\.parent=self.*guardcontext\.coordinator\.lastKey!=key', compact(declaration(native(), "func updateUIView(")))))
    def locales():
        entries = json.loads(s["strings"])["strings"][TITLE]["localizations"]
        return len(entries) == 18 and entries["zh-Hans"]["stringUnit"]["value"] == "百轮前自动压缩" and all(x["stringUnit"]["value"].strip() for x in entries.values())
    check("menu.18-locales", locales)
    check("budget.max-agent-turns-unchanged", lambda: bool(re.search(r'\bstatic\s+let\s+maxAgentTurns\s*=\s*500\s*\n', mask(s['vm']))) and 'letturnCap=helperConfig?.maxTurns??Self.maxAgentTurns' in compact(s["loop"]))
    check("budget.max-inloop-compactions-unchanged", lambda: 'staticletmaxInLoopCompactions=3' in compact(s["vm"]))
    check("budget.no-midloop-turn-reset", lambda: len(re.findall(r'\bturnCount\s*=\s*0\b', mask(s["loop"]))) == 1 and not re.search(r'\bturnCap\s*=(?![=])', mask(s["loop"])[mask(s["loop"]).index('loopLabel:'):]))
    add_wiring_contracts(s, check)
    return results


def error_assertions(s):
    positive = [
        '[session_turn_limit_exceeded]',
        '[400] [session_turn_limit_exceeded]',
        '[session_turn_limit_exceeded] 当前会话模型已回复 100 轮，达到上限。',
        '[session_turn_limit_exceeded] This conversation has reached 100 model turns. Run /compact to continue.',
        '[400] This conversation has reached 100 model turns. Run /compact to continue with a summarized context, or /new to start a new session.',
        '[400] 当前会话模型已回复 100 轮，达到上限。Codex 请输入 /compact 压缩上下文后继续，或输入 /new 新开会话；其他客户端请新建对话。',
    ]
    negative = [
        '[quota_exceeded] daily quota exceeded',
        '[400] daily quota exceeded',
        '[429] [session_turn_limit_exceeded] 100 model turns',
        '[session_turn_limit_exceeded] This conversation has reached 1000 model turns.',
        '[400] [session_turn_limit_exceeded] This conversation has reached 1000 model turns.',
        '[session_turn_limit_exceeded] 当前会话模型已回复1000轮，达到上限。',
        '[400] invalid request', '[401] This conversation has reached 100 model turns.',
        '[403] This conversation has reached 100 model turns.',
        '[429] This conversation has reached 100 model turns.',
        '[400] insufficient balance', '[400] daily quota exceeded 100 requests',
        '[400] This conversation has reached 1000 model turns.',
        'This conversation has reached 100 model turns.',
        '[400] maximum output tokens is 100',
    ]
    rows = []
    for expected, messages in [(True, positive), (False, negative)]:
        for index, message in enumerate(messages):
            literal = json.dumps(message, ensure_ascii=False)
            rows.append(f'expect(AutoCompactTurnPolicy.isModelTurnLimitMessage({literal}) == {str(expected).lower()}, "error classification {expected} {index}")')
    rows.extend([
        'let exact = LLMError.providerError(message: "[400] This conversation has reached 100 model turns. Run /compact to continue.")',
        'expect(exact.isModelTurnLimit, "typed provider error accepted")',
        'expect(!exact.isFallbackable && !exact.isRetryable, "exact error bypasses generic fallback/retry")',
        'for error in [LLMError.cancelled, .rateLimited(), .invalidAPIKey(), .raccoonRateLimited(code: nil), .accountRestricted(code: nil, retryAfter: nil), .transientError(message: "[400] This conversation has reached 100 model turns. Run /compact to continue."), .providerError(message: "HTTP 400: invalid request")] { expect(!error.isModelTurnLimit, "unrelated typed error rejected") }',
    ])
    return "\n    ".join(rows)


def recovery_assertions(s):
    # Delivery is intentionally fail-closed; no synthetic recovery state machine.
    return 'expect(!exact.isRetryable && !exact.isFallbackable, "fail-closed mode never automatically replays rejected request")'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--require-swift", action="store_true", help="missing swiftc MUST fail")
    mode.add_argument("--static-only", action="store_true", help="explicitly skip all Swift runtime checks")
    parser.add_argument("--emit-swift", type=Path)
    parser.add_argument("--output-dir", type=Path)
    args = parser.parse_args()
    parser_tests()
    try:
        sources = {key: (args.root / path).read_text() for key, path in PATHS.items()}
    except OSError as error:
        print("FAIL source unavailable:", error)
        return 1
    results = contracts(sources)
    for name, passed in results.items():
        print(("PASS" if passed else "FAIL") + " STATIC " + name)
    report = {"root": str(args.root.resolve()), "static": results,
              "source_sha256": {k: hashlib.sha256(v.encode()).hexdigest() for k, v in sources.items()},
              "extraction_sha256": {}, "mutations": {}, "swift": "not-run"}
    failures = sum(not value for value in results.values())
    emitted = None
    try:
        report["extraction_sha256"] = {k: hashlib.sha256(v.encode()).hexdigest() for k, v in extract(sources).items()}
        emitted = build_swift(sources)
        report["harness_sha256"] = hashlib.sha256(emitted.encode()).hexdigest()
        if args.emit_swift:
            args.emit_swift.parent.mkdir(parents=True, exist_ok=True)
            args.emit_swift.write_text(emitted)
            print("EMIT extracted Swift:", args.emit_swift)
    except (ValueError, KeyError, OSError) as error:
        failures += 1
        print("FAIL extraction/emit:", error)
    variants = []
    if all(results.values()):
        try:
            variants = mutants(sources)
            for name, changed, expected, runtime in variants:
                detected = not contracts(changed, only=expected)[expected]
                if runtime:
                    # The runtime mutant must change an actually emitted
                    # production declaration, never just fixture glue or scans.
                    changed_parts = extract(changed)
                    original_parts = extract(sources)
                    if not any(value != original_parts[key] for key, value in changed_parts.items()):
                        raise ValueError('runtime mutant changes no extracted production: ' + name)
                    if build_swift(changed) == emitted:
                        raise ValueError('runtime mutant emitted unchanged harness: ' + name)
                report["mutations"][name] = {"static_detected": detected, "runtime_required": runtime, "swift": "not-run"}
                print(("PASS" if detected else "FAIL") + " STATIC MUTANT " + name)
                failures += not detected
        except (ValueError, KeyError) as error:
            failures += 1
            print("FAIL mutation setup:", error)
    else:
        print("SKIP mutations: baseline static contract is not green")
    compiler = shutil.which("swiftc")
    with tempfile.TemporaryDirectory(prefix="auto-compact-turns-") as temporary:
        output = args.output_dir or Path(temporary)
        if args.static_only:
            report["swift"] = "skipped-static-only"
        elif not compiler:
            report["swift"] = "unavailable"
            failures += bool(args.require_swift)
        elif not emitted or not all(results.values()):
            report["swift"] = "blocked-by-baseline"
            failures += 1
        else:
            status, log = run_swift(compiler, emitted, output / "baseline")
            report["swift"] = status
            print(log)
            failures += status != "passed"
            if status == "passed":
                report["runtime_assertions"] = len(re.findall(r"^PASS RUNTIME ", log, re.M))
                for name, changed, _, runtime in variants:
                    if not runtime:
                        continue
                    status, log = run_swift(compiler, build_swift(changed), output / name)
                    killed = status == "runtime-failed" and "FAIL RUNTIME" in log
                    report["mutations"][name].update({"runtime_detected": killed, "swift": status})
                    print(("PASS" if killed else "FAIL") + " RUNTIME MUTANT " + name + " " + status)
                    failures += not killed
        print("SWIFT:", report["swift"], "(static is NOT compilation/runtime validation)")
        report["failures"] = failures
        if args.output_dir:
            args.output_dir.mkdir(parents=True, exist_ok=True)
            (args.output_dir / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
            if emitted:
                (args.output_dir / "extracted.swift").write_text(emitted)
    print(f"STATIC: {sum(results.values())}/{len(results)}; MUTANTS: {len(report['mutations'])}; failures: {failures}")
    return int(bool(failures))


def enclosing_blocks(source, position):
    """Actual executable brace blocks containing a call (comments/strings masked)."""
    code = mask(source)
    stack = []
    for hit in re.finditer(r'[{}]', code[:position]):
        i, ch = hit.start(), hit.group()
        if ch == "{": stack.append(i)
        elif ch == "}": stack.pop()
    return [(opening, end_delimiter(code, opening)) for opening in stack]


def block_containing(source, needle, predicate=lambda text: True):
    code = mask(source)
    positions = [m.start() for m in re.finditer(re.escape(needle), code)]
    for position in positions:
        for start, end in reversed(enclosing_blocks(source, position)):
            fragment = source[start:end]
            if predicate(fragment):
                return fragment
    raise ValueError("no containing executable block for " + needle)


def replace_body(decl, body):
    opening = mask(decl).index("{")
    return decl[:opening] + "{ " + body + " }"


def mutants(s):
    variants = []
    def add(name, key, old, new, expected, runtime=False):
        if old == new or s[key].count(old) != 1:
            raise ValueError("mutation anchor absent/ambiguous: " + name)
        changed = dict(s)
        changed[key] = s[key].replace(old, new, 1)
        variants.append((name, changed, expected, runtime))
    p = extract(s)
    trigger = declaration(p["POLICY"], "static func shouldCompact(")
    add("threshold-disabled", "policy", trigger, replace_body(trigger, "false"), "policy.trigger-independent-of-token-policy", True)
    add("disabled-preference-ignored", "policy", trigger, replace_body(trigger, "assistantTurns >= triggerTurns"), "policy.trigger-independent-of-token-policy", True)
    count = declaration(p["POLICY"], "static func countResponsesModelTurns(")
    add("count-only-assistant-messages", "policy", count, replace_body(count, 'items.filter { ($0["role"] as? String) == "assistant" }.count'), "wire.count-includes-reasoning-and-calls", True)
    add("sanitizer-bypassed", "openai", p["CONVERT"], p["CONVERT"].replace("return Self.sanitizeResponsesToolPairing(result, logger: logger)", "return result"), "wire.converter-sanitizes", True)
    for name, slot, expected in [("outer-key-bit-omitted", "TOOLBAR_KEY", "menu.outer-key"), ("native-key-bit-omitted", "NATIVE_KEY", "menu.native-key")]:
        old = p[slot]
        new, count = re.subn(r"\blet\s+autoCompactBefore100TurnsEnabled\s*:\s*Bool\b", "", old)
        if count != 1: raise ValueError("key mutation must remove one field")
        add(name, "toolbar", old, new, expected, True)
    callback = declaration(s["view"], "onToggleBefore100Turns:")
    add("toggle-compacts-immediately", "view", callback, callback[:-1] + "; vm.compactAll() }", "menu.toggle-preference-only", True)
    old = p["CACHE_DERIVE"]
    add("random-cache-key", "openai", old, replace_body(old, "UUID().uuidString"), "cache.original-key-function-unchanged", True)
    error = declaration(p["ERROR"], "static func isModelTurnLimitMessage(")
    add("any-400-classified", "error", error, replace_body(error, 'message.contains("400")'), "error.exact-400-and-model-turn-message", True)
    add_wiring_mutants(s, add)
    return variants


def add_wiring_contracts(s, check):
    """Causal checks within real functions/branches, not keyword presence."""
    def loop(): return declaration(s["loop"], "func runAgentLoopCore(")
    def run(): return compact(loop())
    def policy(): return declaration(s["policy"], "enum AutoCompactTurnPolicy")
    def classifier(): return declaration(s["error"], "static func isModelTurnLimitMessage(")
    check("loop.real-trigger-before-dispatch", lambda: 'letrequiresTurnCompaction=pendingTurnCompaction||AutoCompactTurnPolicy.shouldCompact(assistantTurns:wireTurnsBefore,enabled:autoCompactBefore100TurnsEnabled)' in run() and run().index('letrequiresTurnCompaction=') < run().index('replanTrim(site:"in-loop"') < run().index('streamWithGroupFallback('))
    check("loop.provider-wire-count-before-dispatch", lambda: bool(re.search(r'provider\.modelTurnCount\([^)]*\)', run().split('streamWithGroupFallback(', 1)[0])))
    check("loop.new-setting-fed-to-trigger", lambda: bool(re.search(r'AutoCompactTurnPolicy\.shouldCompact\(assistantTurns:\w+,enabled:autoCompactBefore100TurnsEnabled\)', run())))
    check("loop.trigger-overrides-token-ok", lambda: turn_branch_drives_compaction(s))
    check("loop.summary-economics-cannot-skip-turn-trigger", lambda: economics_guard(s))
    check("loop.shared-budget-preserved", lambda: 'compactionsThisLoop<Self.maxInLoopCompactions' in run() and 'compactionsThisLoop+=1' in run())
    check("loop.progress-controls-stop", lambda: progress_stops(s))
    check("loop.cancel-after-compaction-before-retry", lambda: cancellation_guard(s))
    check("loop.no-counter-reset", lambda: 'turnCount=0' not in compact(loop()[loop().index('loopLabel:'):]))
    check("error.exact-400-and-model-turn-message", lambda: all(x in classifier() for x in ['400', '100']) and ('model' in classifier().lower() or '模型' in classifier()) and len(compact(classifier())) > 180)
    check("error.typed-provider-only", lambda: 'case.providerError(letmessage)=self' in compact(declaration(s["error"], "var isModelTurnLimit:")) and 'Self.isModelTurnLimitMessage(message)' in compact(declaration(s["error"], "var isModelTurnLimit:")))
    check("error.no-fallback", lambda: 'ifisModelTurnLimit{returnfalse}' in compact(declaration(s["error"], "var isFallbackable:")))
    check("error.failclosed-no-automatic-replay", lambda: 'shouldRecoverTurnLimit' not in mask(s["policy"]) and 'shouldRecoverTurnLimit' not in run() and 'pendingTurnLimitRecovery' not in run())
    check("wire.count-includes-reasoning-and-calls", lambda: all(x in declaration(policy(), "static func countResponsesModelTurns(") for x in ['"reasoning"', '"function_call"', '"assistant"']))
    check("wire.converter-sanitizes", lambda: 'returnSelf.sanitizeResponsesToolPairing(result,logger:logger)' in compact(declaration(s["openai"], "func convertMessagesResponsesAPI(")))
    check("wire.actual-request-converts", lambda: 'letinputMessages=convertMessagesResponsesAPI(messages)' in compact(declaration(s["openai"], "private func streamResponsesAPI(")))
    check("wire.provider-override-uses-real-converter", lambda: 'returnAutoCompactTurnPolicy.countResponsesModelTurns(convertMessagesResponsesAPI(messages))' in compact(declaration(s["openai"], "func modelTurnCount(")))
    check("wire.protocol-requirement", lambda: 'funcmodelTurnCount(messages:[AgentMessage])->Int' in compact(declaration(s["message"], "protocol AgentProvider")))
    check("error.wrapper-forwards-independent-classifier", lambda: compact(declaration(policy(), "static func isModelTurnLimitMessage(")) == 'staticfuncisModelTurnLimitMessage(_message:String)->Bool{LLMError.isModelTurnLimitMessage(message)}' and 'AutoCompactTurnPolicy' not in mask(s["error"]))
    check("error.no-retry", lambda: 'case.invalidAPIKey,.providerError,.decodingError,.rateLimited,.raccoonRateLimited,.accountRestricted,.cancelled,.unknown:returnfalse' in compact(declaration(s["error"], "var isRetryable:")))
    check("dispatch.final-provider-and-message-gate", lambda: final_dispatch_gate(s))
    check("fallback.all-handling-catches-short-circuit-first", lambda: fallback_catches(s))
    check("fallback.precise-error-and-preflight-rethrown", lambda: all(x in compact(declaration(s["fallback"], "private func checkStreamCancellation(")) for x in ['iferrorisModelTurnPreflightError{throwerror}', 'ifllmError.isModelTurnLimit{throwerror}', 'trycheckStreamCancellation(underlying)']))
    check("loop.pending-recheck-budgeted-no-hot-loop", lambda: pending_budget(s))
    check("loop.untrimmed-progress-count", lambda: run().count('provider.modelTurnCount(messages:applyRequestImageBudget(compactedAgentHistory()))') == 1 and 'letfittedHistory=compactedAgentHistory(modelTurnCounter:{provider.modelTurnCount(messages:self.applyRequestImageBudget($0))})' in run() and 'letwireTurnsAfter=provider.modelTurnCount(messages:applyRequestImageBudget(fittedHistory))' in run())
    check("loop.seal-new-bubble-and-reset-blocks", lambda: all(x in run() for x in ['sealed.isAwaitingModelResponse=false', 'letfresh=ChatMessage(role:.assistant,content:"",blocks:[])', 'runMsgId=fresh.id', 'committedBlockCount=0', 'self.committedBlockCount=0', 'self.prevCommittedBlockCount=0']))
    check("error.sse-preserves-structured-code", lambda: sse_error_code(s))


def final_dispatch_gate(s):
    source = declaration(s["fallback"], "private func openAgentStream(")
    code = compact(source)
    gate = 'ifAutoCompactTurnPolicy.shouldCompact(assistantTurns:modelTurns,enabled:autoCompactBefore100TurnsEnabled){canResume=truethrowModelTurnPreflightError(count:modelTurns)}'
    return (gate in code and code.index('provider.modelTurnCount(messages:messages)') < code.index(gate) < code.index('provider.streamAgentMessage(')
            and compact(s["fallback"]).count('provider.streamAgentMessage(') == 1
            and '.streamAgentMessage(' not in compact(s["loop"]))


def fallback_catches(s):
    # Account for every catch after the first open. Two trace-only rethrows
    # and the stop-only catch must never be mistaken for recovery guards.
    code = mask(s['fallback'])
    code = code[code.index('let stream = try await openAgentStream('):]
    catches = [re.sub(r'\s+', '', code[m.start():end_delimiter(code, m.end()-1)])
               for m in re.finditer(r'\bcatch\b[^{]*\{', code)]
    trace = 'catch{trace.abandon(error:error,userStopped:userDidCancel||Task.isCancelled)throwerror}'
    stop = 'StopRouting.endsRun(taskCancelled:Task.isCancelled,userStopped:userDidCancel)'
    terminate = '{logger.info()StreamTraceRegistry.shared.noteUserStop(fallback:,at:)throwCancellationError()}'
    retry = 'catchleterrorasLLMErrorwhereerror.isRetryable'
    expected = [
        trace, retry + '&&' + stop + terminate,
        retry + '{trycheckStreamCancellation(error)',
        'catch{self.autoRetryAttempt=0trycheckStreamCancellation(error)',
        trace,
        'catchletrawErrorasLLMErrorwhererawError.isFallbackable{'
        'leterror=rawError.withRateLimitCause(carriedCause)if' + stop + terminate + 'trycheckStreamCancellation(rawError)',
        'catch{if' + stop + terminate + 'trycheckStreamCancellation(error)',
        'catchletrawRetryError{ifuserDidCancel{throwCancellationError()}trycheckStreamCancellation(rawRetryError)',
    ]
    return len(catches) == len(expected) and all(body.startswith(prefix) for body, prefix in zip(catches, expected))


def pending_budget(s):
    source = declaration(s["loop"], "func runAgentLoopCore(")
    code = compact(source)
    expected = 'letrequiresTurnCompaction=pendingTurnCompaction||AutoCompactTurnPolicy.shouldCompact(assistantTurns:wireTurnsBefore,enabled:autoCompactBefore100TurnsEnabled)'
    final = 'ifAutoCompactTurnPolicy.shouldCompact(assistantTurns:finalModelTurns,enabled:autoCompactBefore100TurnsEnabled){pendingTurnCompaction=trueturnCount-=1continueloopLabel}'
    # The shared budget block now also admits the independent custom-round
    # cadence. The 95-wire turn trigger must still be charged against the SAME
    # ceiling (no second budget, no free retry).
    merged = 'letrequiresRoundCompaction=requiresTurnCompaction||requiresCustomRoundCompaction'
    budget = 'ifcompactionsThisLoop<Self.maxInLoopCompactions,requiresRoundCompaction||!lastInLoopCompactionMadeNoProgress,letanchorId=compactAnchorId{'
    if not all(x in code for x in [expected, final, merged, budget, 'compactionsThisLoop+=1']):
        return False
    opening = mask(source).index('{', mask(source).index('if compactionsThisLoop <'))
    end = end_delimiter(mask(source), opening)
    branch = compact(source[opening:end])
    after = compact(source[end:])
    # End the budgeted block first; nested `if` in the stop notice cannot hide
    # a continue. A custom-round anchor guard may precede the turn stop, but
    # the 95-wire exhaustion stop must still fire before any send decision.
    stop = after.split('letsettle=settleWithoutCompacting()', 1)[0]
    return (branch.index('compactionsThisLoop+=1') < branch.index('awaitcompactBefore(')
            and progress_stops(s) and 'pendingTurnCompaction=false' in branch
            and bool(re.search(r'ifrequiresTurnCompaction\{', stop)) and 'breakloopLabel' in stop
            and 'continue' not in mask(stop) and code.index(final) < code.index('streamWithGroupFallback('))


def sse_error_code(s):
    source = declaration(s["openai"], "private func streamResponsesAPI(")
    branch = source.split('case "response.failed":', 1)[1].split('case "response.incomplete":', 1)[0]
    chat = s["openai"].split("// Check for error in SSE stream", 1)[1].split("// [T-agent-model-identity]", 1)[0]
    parser = declaration(s["openai"], "private static func streamingProviderError(")
    return (
        'let code = (err?["code"] as? String)' in branch
        and 'throw LLMError.providerError(message: "[\\(code)] \\(message)")' in branch
        and 'throw Self.streamingProviderError(error)' in chat
        and 'rawCode as? String' in parser and 'rawCode as? Int' in parser
        and 'return .providerError(message: "[\\(code)] \\(message)")' in parser
        and 'ifevent' not in compact(chat)
        and 'iflet error=event["error"]as?[String:Any]{throwSelf.streamingProviderError(error)}'.replace(' ', '') in compact(source)
        and 'iftype=="error"{throwSelf.streamingProviderError(event)}' in compact(source)
    )



def turn_branch_drives_compaction(s):
    # Adapted to production local names below when implementation is ready.
    loop = declaration(s["loop"], "func runAgentLoopCore(")
    branch = block_containing(loop, "AutoCompactTurnPolicy.shouldCompact(", lambda x: 'inLoopVerdict' in x and 'compactBefore(' in x)
    return bool(re.search(r'if[^{}]*(?:turnCompact|roundCompact|turnLimit)[^{}]*\{[^{}]*inLoopVerdict\s*=\s*\.needsCompact', mask(branch), re.I))


def economics_guard(s):
    source = declaration(s["loop"], "func runAgentLoopCore(")
    code = mask(source)
    # Collapse-first may only pre-empt a compaction when NOTHING is requiring
    # one. `requiresRoundCompaction` is the merged OR of the 95-wire turn
    # trigger and the custom-round cadence, so neither can be skipped by the
    # summary-economics shortcut.
    merged = 'letrequiresRoundCompaction=requiresTurnCompaction||requiresCustomRoundCompaction' in compact(source)
    hit = re.search(r'if\s+!requiresRoundCompaction\s*&&\s*summaryWouldFreeLittle\(measured:\s*measureOutboundContextTokens\(\)\)\s*\{', code)
    if not hit or not merged:
        return False
    opening = code.index('{', hit.start())
    branch = compact(source[opening:end_delimiter(code, opening)])
    return 'allowCollapse:true' in branch and 'break' in branch


def progress_stops(s):
    source = declaration(s["loop"], "func runAgentLoopCore(")
    code = mask(source)
    hit = re.search(r'guard\s+AutoCompactTurnPolicy\.madeProgress\(', code)
    if not hit:
        return False
    args_end = end_delimiter(code, code.index('(', hit.start()))
    opening = code.index('{', args_end)
    if code[args_end:opening].strip() != 'else':
        return False
    stop = compact(source[opening:end_delimiter(code, opening)])
    call = compact(source[hit.start():args_end])
    return (call == 'guardAutoCompactTurnPolicy.madeProgress(before:wireTurnsBefore,after:wireTurnsAfter,markerBefore:markerBefore,markerAfter:cachedLatestMarker?.id)'
            and 'breakloopLabel' in stop and 'canResume=true' in stop
            and 'continue' not in mask(stop))


def cancellation_guard(s):
    loop = declaration(s["loop"], "func runAgentLoopCore(")
    code = compact(loop)
    start = code.index('awaitcompactBefore(')
    end = code.index('continue', start)
    return 'Task.isCancelled' in code[start:end] or 'Task.checkCancellation()' in code[start:end]


def add_wiring_mutants(s, add):
    loop = declaration(s["loop"], "func runAgentLoopCore(")
    call = re.search(r'AutoCompactTurnPolicy\.shouldCompact\([^)]*\)', mask(loop))
    if not call: raise ValueError("missing main loop trigger mutation anchor")
    old = loop[call.start():call.end()]
    add("main-loop-trigger-removed", "loop", old, "false", "loop.real-trigger-before-dispatch")
    defaults = declaration(s["policy"], "static func isEnabled(")
    add("default-off", "policy", defaults, replace_body(defaults, 'defaults.bool(forKey: settingsKey)'), "preference.default-on-nonmutating", True)
    progress = declaration(s["policy"], "static func madeProgress(before: Int, after: Int, markerBefore: String?, markerAfter: String?)")
    add("progress-always-accepted", "policy", progress, replace_body(progress, 'true'), "policy.progress-requires-new-marker-and-under-threshold", True)
    add("summary-economics-bypasses-turn-trigger", "loop", 'if !requiresRoundCompaction && summaryWouldFreeLittle(', 'if summaryWouldFreeLittle(', "loop.summary-economics-cannot-skip-turn-trigger")
    add("pending-turn-bypasses-budget", "loop", 'compactionsThisLoop += 1', 'compactionsThisLoop += 0', "loop.pending-recheck-budgeted-no-hot-loop")
    gate = declaration(s["fallback"], "private func openAgentStream(")
    damaged = gate.replace('throw ModelTurnPreflightError(count: modelTurns)', 'return try await provider.streamAgentMessage(messages: messages, systemPrompt: systemPrompt, tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)')
    add("final-dispatch-gate-bypassed", "fallback", gate, damaged, "dispatch.final-provider-and-message-gate")
    check = declaration(s["fallback"], "private func checkStreamCancellation(")
    add("turn-error-fallback-short-circuit-removed", "fallback", check, check.replace('if llmError.isModelTurnLimit { throw error }', ''), "fallback.precise-error-and-preflight-rethrown", True)
    catches = s["fallback"].replace('try checkStreamCancellation(error)', '/* short-circuit removed */')
    add("fallback-catch-all-short-circuit-removed", "fallback", s["fallback"], catches, "fallback.all-handling-catches-short-circuit-first")
    provider_count = declaration(s["openai"], "func modelTurnCount(")
    add("provider-wire-count-replaced-by-assistants", "openai", provider_count, replace_body(provider_count, 'messages.filter { $0.role == .assistant }.count'), "wire.provider-override-uses-real-converter", True)
    fallback = declaration(s["error"], "var isFallbackable:")
    add("exact-error-fallback-enabled", "error", fallback, fallback.replace('if isModelTurnLimit { return false }', ''), "error.no-fallback", True)
    parser = declaration(s["openai"], "private static func streamingProviderError(")
    numeric_only = parser.replace('(rawCode as? String) ?? ', '')
    add("sse-symbolic-code-dropped", "openai", parser, numeric_only, "error.sse-preserves-structured-code", True)


if __name__ == "__main__":
    raise SystemExit(main())
