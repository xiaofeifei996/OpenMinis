#!/usr/bin/env python3
"""Offline custom-round regression. Literal Swift extraction; never simulates runtime.

Static guards are wiring checks, not Swift execution. Fixtures only provide data
and environmental storage types: all cadence/classification/anchor business logic
is extracted byte-for-byte. No app, network, model, standard defaults or git writes.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import test_auto_compact_turns as old

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = 'src/ios/MinisTests/Standalone/CustomCompactRoundsRegression.swift'
PATHS = {k: old.PATHS[k] for k in ('policy', 'message', 'compact', 'vm', 'loop', 'menu', 'toolbar', 'navigation', 'view', 'persist')}
PATHS.update(raw='src/ios/Agent/Chat/ChatStoreModels.swift',
             schema='src/ios/Agent/Chat/ChatStore+Schema.swift',
             conversion='src/ios/Agent/Chat/RawMessage+Conversion.swift',
             db='src/ios/Agent/Chat/ChatStore+Messages.swift')

def sha(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()

def constant(source, name):
    """Extract one actual static-let statement, including multiline literals."""
    code = old.mask(source)
    hits = list(re.finditer(r'\bstatic\s+let\s+' + re.escape(name) + r'\b[^=]*=', code))
    if len(hits) != 1:
        raise ValueError('constant must be unique: ' + name)
    start, pos = hits[0].start(), hits[0].end()
    # Mask with strings retained distinguishes newline in multiline string.
    lexical = old.mask(source, strings=False)
    while pos < len(source):
        if code[pos] in '([{':
            pos = old.end_delimiter(code, pos)
        elif code[pos] == '\n' and lexical[pos] == '\n':
            # A statement beginning on the next line is Swift's conventional
            # formatting here; validate via compiler before any runtime claim.
            if source[hits[0].end():pos].strip():
                return source[start:pos].rstrip()
            pos += 1
        else:
            pos += 1
    raise ValueError('unterminated constant: ' + name)

def extract(s, manifest):
    fragments = {}
    def take(name, key, needle=None, const=None):
        text = constant(s[key], const) if const else old.declaration(s[key], needle)
        offset = s[key].index(text)
        fragments[name] = text
        manifest['fragments'][name] = dict(path=PATHS[key], char_offset=offset,
            char_length=len(text), byte_offset=len(s[key][:offset].encode()),
            byte_length=len(text.encode()), sha256=sha(text), line=s[key][:offset].count('\n') + 1)
    for name, key, needle in [
        ('policy', 'policy', 'enum CustomCompactRoundPolicy'),
        ('part', 'message', 'enum AgentContentPart:'),
        ('reasoning', 'message', 'struct ReasoningEcho:'),
        ('message', 'message', 'struct AgentMessage:'),
        ('marker', 'raw', 'struct CompactMarker:'),
        ('nudge', 'raw', 'static func isInternalUserNudgeText('),
        ('bridge', 'raw', 'static func isInternalBridgeText('),
        ('prompt', 'compact', 'static func isCustomCompactUserPrompt('),
        ('adapter', 'compact', 'func completedCustomCompactRounds('),
        ('dispatch', 'compact', 'func customCompactHasRealDispatchPrompt('),
        ('boundary', 'compact', 'func customCompactCoveredIndex('),
        ('anchor', 'compact', 'func customCompactAnchor('),
        ('input', 'menu', 'private var customValue:')]:
        take(name, key, needle)
    for name in ('internalBridgeText', 'scheduledInsertBridgeText', 'internalBridgeTexts',
                 'scheduledResumeNudgeText', 'userAskTextAskNudgeText',
                 'userAskRetryNudgeText', 'helperClosingNudgeText', 'internalUserNudgeTexts'):
        take(name, 'raw', const=name)
    take('prefixes', 'compact', const='syntheticUserTextPrefixes')
    # New core may introduce pure helper(s) used by the extracted adapter. Take
    # custom-prefixed functions only if referenced, never silently mirror logic.
    selected = '\n'.join(fragments.values())
    for match in re.finditer(r'(?:static\s+)?func\s+(\w*(?:CustomCompact|customCompact)\w*)\s*\(', old.mask(s['compact'])):
        name = match.group(1)
        if name in ('isCustomCompactUserPrompt', 'completedCustomCompactRounds', 'customCompactCoveredIndex', 'customCompactAnchor', 'customCompactHasRealDispatchPrompt', 'customCompactAttemptKey'):
            continue
        if re.search(r'\b' + re.escape(name) + r'\s*\(', selected):
            take('helper_' + name, 'compact', match.group(0))
    return fragments

def assemble(f, fixture):
    # Structural shells only; no alternate counting, event or anchor behavior.
    source = 'import Foundation\n'
    source += '\n'.join(f[k] for k in ('policy', 'part', 'reasoning', 'message', 'marker'))
    source += '\nenum RawMessage {\n' + '\n'.join(f[k] for k in (
        'internalBridgeText', 'scheduledInsertBridgeText', 'internalBridgeTexts',
        'scheduledResumeNudgeText', 'userAskTextAskNudgeText', 'userAskRetryNudgeText',
        'helperClosingNudgeText', 'internalUserNudgeTexts', 'nudge', 'bridge')) + '\n}\n'
    source += '''
// Environmental UI row storage, NOT an implementation of production logic.
struct HarnessRow {
 var id = UUID()
 var role: AgentMessage.Role
 var historyAnchorId: UUID? = nil
 var isQueued = false
 var agentCallback: String? = nil
 var error: String? = nil
 var completedAt: Date? = nil
 var isSuccessfulTurnEnd: Bool? = nil
}
struct AIChatViewModel {
 var agentHistory: [AgentMessage] = []
 var messages: [HarnessRow] = []
 var cachedLatestMarker: CompactMarker? = nil
'''
    source += '\n'.join(f[k] for k in ('prefixes', 'prompt', 'adapter', 'dispatch', 'boundary', 'anchor'))
    source += '\n' + '\n'.join(v for k, v in f.items() if k.startswith('helper_')) + '\n}\n'
    # The exact private computed property is invoked from its own type. Only
    # state storage is supplied; ASCII validation stays literal production.
    source += '\nstruct CustomInputProbe {\n var customText: String\n' + f['input']
    source += '\n var result: Int? { customValue }\n}\n' + fixture
    for text in f.values():
        if text not in source:
            raise ValueError('fragment not literal in emitted source')
    return source

def unified_menu_checks(s):
    """Check the single-row entry and the shared settings page; no rendering claim."""
    toolbar = s['toolbar']
    fallback = old.declaration(toolbar, 'private struct ChatTrailingMenu:')
    native = old.declaration(toolbar, 'struct ChatTrailingMenuButton:')
    sheet = old.declaration(s['menu'], 'private struct CustomCompactRoundsSheet:')
    nav = s['view']
    f, n = old.compact(fallback), old.compact(native)
    sheet_c, nav_c = old.compact(sheet), old.compact(nav)
    rounds = 'CustomCompactRoundsDisplay.menuTitle('
    safety = 'AppLocalized("Auto-CompactBefore100Turns")'
    # One row per menu, titled "Auto-Compact", opening the shared page.
    sw_row = 'Button{onCustomCompactRounds()}label:{Label(AppLocalized("Auto-Compact")'
    ui_row = 'UIAction(title:AppLocalized("Auto-Compact"),image:UIImage(systemName:"slider.horizontal.3")){_incoordinator.parent.onCustomCompactRounds()}'
    sw_ok = bool(sw_row in f and f.count('Button{onCustomCompactRounds()}') == 1
                 and f.count('AppLocalized("Auto-Compact")') == 1
                 and 'AppLocalized("Auto-CompactBefore100Turns")' not in f
                 and rounds not in f)
    ui_ok = bool(ui_row in n and n.count('coordinator.parent.onCustomCompactRounds()') == 1
                 and n.count('AppLocalized("Auto-Compact")') == 1
                 and 'AppLocalized("Auto-CompactBefore100Turns")' not in n
                 and rounds not in n
                 and not re.search(r'UIMenu\(title:\s*AppLocalized\("Auto-Compact"\)', n))
    # The page owns both controls and both are live-wired.
    page_ok = bool(safety in sheet_c
                   and 'get:{before100Turns},set:{newValueinbefore100Turns=newValueonToggleBefore100Turns(newValue)}' in sheet_c
                   and 'onToggleBefore100Turns:(Bool)->Void' in old.compact(old.declaration(s['menu'], 'struct CustomCompactRoundsSheetModifier:'))
                   and 'onToggleBefore100Turns:{vm.autoCompactBefore100TurnsEnabled=$0}' in nav_c
                   and 'currentBefore100Turns:{vm.autoCompactBefore100TurnsEnabled}' in nav_c)
    # Manual compaction and Clear stay outside the entry, in their old order.
    manual_clear = True
    for row, token, full in ((sw_row, 'Button{onCustomCompactRounds()}', f),
                             (ui_row, 'UIAction(title:AppLocalized("Auto-Compact")', n)):
        # Exactly one entry, and it must sit between the two manual rows.
        if full.count(token) != 1 or row not in full:
            manual_clear = False
        else:
            manual_clear = manual_clear and 0 <= full.find('AppLocalized("CompactMessages")') < full.find(row) < full.find('AppLocalized("ClearChat")')
    return {
        'single-auto-menu-row': sw_ok,
        'single-auto-menu-row-native': ui_ok,
        'auto-page-owns-both-controls': page_ok,
        'manual-and-clear-outside-auto-menu': manual_clear,
    }


def unified_menu_self_tests(s):
    """In-memory source negative controls; not Swift/runtime tests."""
    assert all(unified_menu_checks(s).values()), 'unified menu baseline'
    toolbar, menu, nav = s['toolbar'], s['menu'], s['navigation']
    variants = [
        ('second-row-restored', 'toolbar',
         'Button { onNewChat() }',
         'Button { onCustomCompactRounds() } label: { Label("x", systemImage: "x") }\n            Button { onNewChat() }',
         'single-auto-menu-row'),
        ('native-row-disconnected', 'toolbar',
         'coordinator.parent.onCustomCompactRounds()',
         'coordinator.parent.onCompact()',
         'single-auto-menu-row-native'),
        ('page-toggle-disconnected', 'menu',
         'onToggleBefore100Turns(newValue)',
         '',
         'auto-page-owns-both-controls'),
        ('page-value-not-live', 'view',
         'currentBefore100Turns: { vm.autoCompactBefore100TurnsEnabled }',
         'currentBefore100Turns: { false }',
         'auto-page-owns-both-controls'),
        ('auto-row-above-manual-compact', 'toolbar',
         'Button { onCompact() }',
         'Button { onCustomCompactRounds() } label: { Label("y", systemImage: "y") }\n            Button { onCompact() }',
         'manual-and-clear-outside-auto-menu'),
    ]
    for name, key, before, after, expected in variants:
        source = s[key]
        if source.count(before) != 1 or before == after:
            raise ValueError('invalid menu source negative: ' + name)
        changed = dict(s, **{key: source.replace(before, after, 1)})
        assert not unified_menu_checks(changed)[expected], 'menu source negative missed: ' + name
    return dict(source_negative_controls=len(variants), swift_runtime_claims=0)

def refined_sheet_checks(s):
    """Scoped source contracts only; not a SwiftUI/rendering/runtime claim."""
    def take(source, needle):
        try:
            return old.declaration(source, needle)
        except ValueError:
            return ''
    sheet = take(s['menu'], 'private struct CustomCompactRoundsSheet:')
    body = take(sheet, 'var body:')
    picker = take(sheet, 'private var roundLimitPicker:')
    custom = take(body, 'if selection == nil')
    details = take(sheet, 'private var detailsDisclosure:')
    behavior = take(sheet, 'private func behaviorRow(')
    confirm = take(body, 'ToolbarItem(placement: .confirmationAction)')
    cancel = take(body, 'ToolbarItem(placement: .cancellationAction)')
    toggle_setter = take(body, 'set: { newValue in')
    modifier = take(s['menu'], 'struct CustomCompactRoundsSheetModifier:')
    presentation = take(modifier, 'func body(content: Content)')
    c = old.compact
    sc, bc, pc, cc, dc = map(c, (sheet, body, picker, custom, details))
    refs = lambda name: len(re.findall(r'\b' + name + r'\b', old.mask(sheet)))
    rules = [
        'Model settings apply across chats for this account. Changes take effect at the next send; saving does not compact or clear messages.',
        'A round is a real user prompt with a completed assistant reply, not a tool entry. Tool calls, callbacks and retries do not add rounds.',
        'Existing token-based and before-100-turn safety protections remain independent. Turning this off disables only the custom round limit.',
        'Before-100-turn protection checks serialized model-request entries, not the completed user rounds above.',
        'If this mechanism fails to compact, it will not automatically keep retrying with the same chat, summary boundary and limit. Manual compaction, a limit change, or a new summary boundary allows another attempt.',
        'Only replies with a recorded successful completion count. Older or imported replies without that record are not counted.',
    ]
    return {
        'sheet-compact-optional-menu-picker': bool(pc and 'Picker(AppLocalized("Auto-CompactRounds"),selection:$selection){' in pc
            and '.pickerStyle(.menu)' in pc and pc.count('.tag(') == 3
            and 'Text(AppLocalized("Off")).tag(0asInt?)' in pc
            and 'ForEach([20,30,50],id:\\.self)' in pc and '.tag(limitasInt?)' in pc
            and 'Text(AppLocalized("Custom…")).tag(nilasInt?)' in pc
            and 'option(' not in sc),
        'sheet-custom-field-conditionally-mounted': bool(cc and cc.startswith('ifselection==nil{')
            and cc.count('TextField(') == sc.count('TextField(') == 1
            and 'ifcustomValue==nil{' in cc and '.disabled(' not in cc
            and 'auto-compact-custom-rounds' in cc),
        'sheet-picker-focus-follows-selection': '.onChange(of:selection){valueincustomFieldFocused=value==nil}' in pc
            and '.focused($customFieldFocused)' in cc,
        'sheet-rounds-save-action-exclusive': c(confirm) == 'ToolbarItem(placement:.confirmationAction){Button(AppLocalized("Save")){guardletvalue=valueToSaveelse{return}onSave(value)modelDraft.save()dismiss()}.disabled(valueToSave==nil)}'
            and refs('onSave') == 5,
        'sheet-cancel-remains-dismiss-only': c(cancel) == 'ToolbarItem(placement:.cancellationAction){Button(AppLocalized("Cancel"),role:.cancel){dismiss()}}',
        'sheet-values-read-inside-presentation': '.sheet(isPresented:$isPresented){CustomCompactRoundsSheet(initialLimit:currentLimit(),initialModel:currentModel(),initialBefore100Turns:currentBefore100Turns(),onSave:onSave,onToggleBefore100Turns:onToggleBefore100Turns)}' in c(presentation),
        'sheet-protection-callback-exclusive': c(toggle_setter) == 'set:{newValueinbefore100Turns=newValueonToggleBefore100Turns(newValue)}'
            and refs('onToggleBefore100Turns') == 5,
        'sheet-native-groups-and-accessibility': bool('Form{' in bc and '.systemGroupedBackground' in bc
            and all(c('Text(AppLocalized("' + key + '"))') in bc for key in ('Compaction Frequency', 'Extra Protection', 'How It Works'))
            and '.accessibilityHidden(true)' in bc and 'auto-compact-before-100-turns' in bc
            and 'auto-compact-round-limit' in pc),
        'sheet-behavior-stays-read-only': bool(behavior and bc.count('behaviorRow(') == 2
            and 'Text(title)' in c(behavior) and 'Text(value)' in c(behavior)
            and not re.search(r'\b(?:Button|Toggle|Picker|TextField|onSave|onToggleBefore100Turns)\b', old.mask(behavior))),
        'sheet-details-collapsed-rules-retained': bool(dc.count('DisclosureGroup{') == 1
            and 'isExpanded:' not in dc and bc.count('detailsDisclosure') == 1
            and all(details.count('AppLocalized("' + key + '")') == sheet.count('AppLocalized("' + key + '")') == 1 for key in rules)
            and not re.search(r'\b(?:Button|Toggle|Picker|TextField|onSave|onToggleBefore100Turns)\b', old.mask(details))),
        'sheet-visible-scope-and-safety-copy': c('Text(AppLocalized("Default for models without an override. Off disables only the round limit."))') in bc
            and c('Text(AppLocalized("Independent of the round limit. This switch applies immediately."))') in bc
            and c('Text(AppLocalized("Saving does not compact or clear messages."))') in bc,
    }


def refined_sheet_self_tests(s):
    """Mutate isolated UI source scopes in memory; no Swift runtime claims."""
    assert all(refined_sheet_checks(s).values()), 'refined sheet baseline'
    variants = [
        ('preset-removed', 'private var roundLimitPicker:', '[20, 30, 50]', '[20, 50]', 'sheet-compact-optional-menu-picker'),
        ('custom-tag-wrong-type', 'private var roundLimitPicker:', '.tag(nil as Int?)', '.tag(0)', 'sheet-compact-optional-menu-picker'),
        ('menu-style-lost', 'private var roundLimitPicker:', '.pickerStyle(.menu)', '.pickerStyle(.wheel)', 'sheet-compact-optional-menu-picker'),
        ('custom-condition-inverted', 'var body:', 'if selection == nil {', 'if selection != nil {', 'sheet-custom-field-conditionally-mounted'),
        ('custom-focus-lost', 'private var roundLimitPicker:', 'customFieldFocused = value == nil', 'customFieldFocused = false', 'sheet-picker-focus-follows-selection'),
        ('swipe-autosaves', 'var body:', '.navigationBarTitleDisplayMode(.inline)', '.navigationBarTitleDisplayMode(.inline)\n.onDisappear { onSave(0) }', 'sheet-rounds-save-action-exclusive'),
        ('cancel-autosaves', 'ToolbarItem(placement: .cancellationAction)', 'dismiss()', 'onSave(0); dismiss()', 'sheet-cancel-remains-dismiss-only'),
        ('invalid-save-falls-back', 'ToolbarItem(placement: .confirmationAction)', 'guard let value = valueToSave else { return }', 'let value = valueToSave ?? 0', 'sheet-rounds-save-action-exclusive'),
        ('invalid-save-enabled', 'ToolbarItem(placement: .confirmationAction)', '.disabled(valueToSave == nil)', '', 'sheet-rounds-save-action-exclusive'),
        ('stale-round-value', 'struct CustomCompactRoundsSheetModifier:', 'initialLimit: currentLimit()', 'initialLimit: 20', 'sheet-values-read-inside-presentation'),
        ('stale-protection-value', 'struct CustomCompactRoundsSheetModifier:', 'initialBefore100Turns: currentBefore100Turns()', 'initialBefore100Turns: false', 'sheet-values-read-inside-presentation'),
        ('protection-not-committed', 'set: { newValue in', 'onToggleBefore100Turns(newValue)', '', 'sheet-protection-callback-exclusive'),
        ('cancel-rolls-back-protection', 'ToolbarItem(placement: .cancellationAction)', 'dismiss()', 'onToggleBefore100Turns(false); dismiss()', 'sheet-protection-callback-exclusive'),
        ('behavior-made-interactive', 'private func behaviorRow(', 'Text(value)', 'Button(value) {}', 'sheet-behavior-stays-read-only'),
        ('details-expanded', 'private var detailsDisclosure:', 'DisclosureGroup {', 'DisclosureGroup(isExpanded: .constant(true)) {', 'sheet-details-collapsed-rules-retained'),
        ('legacy-caveat-removed', 'private var detailsDisclosure:', 'Text(AppLocalized("Only replies with a recorded successful completion count. Older or imported replies without that record are not counted."))', '', 'sheet-details-collapsed-rules-retained'),
        ('visible-scope-removed', 'var body:', 'Text(AppLocalized("Default for models without an override. Off disables only the round limit."))', '', 'sheet-visible-scope-and-safety-copy'),
    ]
    sheet = old.declaration(s['menu'], 'private struct CustomCompactRoundsSheet:')
    for name, needle, before, after, expected in variants:
        # Declarations in the modifier live outside the sheet; everything else
        # is scoped inside it so unrelated views cannot satisfy a contract.
        parent = s['menu'] if needle.startswith('struct CustomCompactRoundsSheetModifier:') else sheet
        scope = old.declaration(parent, needle)
        if scope.count(before) != 1 or s['menu'].count(scope) != 1 or before == after:
            raise ValueError('invalid refined sheet negative: ' + name)
        changed = dict(s, menu=s['menu'].replace(scope, scope.replace(before, after, 1), 1))
        assert not refined_sheet_checks(changed)[expected], 'refined sheet negative missed: ' + name
    return dict(source_negative_controls=len(variants), swift_runtime_claims=0)


def static_checks(s, f):
    c = old.compact
    loop, menu, toolbar = c(s['loop']), c(s['menu']), c(s['toolbar'])
    adapter, anchor = c(f['adapter']), c(f['anchor'])
    sheet = old.declaration(s['menu'], 'private struct CustomCompactRoundsSheet:')
    sheet_code = c(sheet)
    cancel = re.search(r'Button\(AppLocalized\("Cancel"\),role:\.cancel\)\{([^{}]*)\}', sheet_code)
    exact = c(old.declaration(s['compact'], 'func compactBefore('))
    strings = json.loads(Path(ROOT, 'src/ios/Localizable.xcstrings').read_text())['strings']
    titles = {
        'Auto-Compact': {'en': 'Auto-Compact', 'zh-Hans': '自动压缩', 'zh-Hant': '自動壓縮'},
    }
    localized_titles = all(strings[key]['localizations'][lang]['stringUnit']['value'] == value
                           for key, values in titles.items() for lang, value in values.items())
    # Queue branch checks are deliberately local: a once-at-entry snapshot or
    # refresh in a different callback cannot satisfy either queue boundary.
    queue_blocks = []
    for name in ('endInjection', 'gapInjection'):
        try:
            queue_blocks.append(c(old.declaration(s['loop'], 'if ' + name + ' != .none')))
        except ValueError:
            queue_blocks.append('')
    def refreshed(block):
        return ('completedCustomCompactRounds(' in block or
                bool(re.search(r'(?:refresh|snapshot)\w*(?:Custom|custom)\w*\(', block)) or
                'customRoundSnapshotNeedsRefresh=true' in block or
                'customRoundSnapshotDirty=true' in block or
                ('customRoundCheckPending=' in block and 'customCompactHasRealDispatchPrompt()' in block and '==.prompts' in block))
    return {
        'literal-policy-adapter-input': all(f[k] in s[p] for k, p in [('policy','policy'), ('adapter','compact'), ('input','menu')]),
        'swiftui-and-uikit-custom-menu': 'Button{onCustomCompactRounds()}' in toolbar and 'UIAction(title:AppLocalized("Auto-Compact")' in toolbar and 'coordinator.parent.onCustomCompactRounds()' in toolbar,
        'single-row-title-localized': localized_titles and not re.search(r'menuTitle\(', menu),
        **unified_menu_checks(s),
        **refined_sheet_checks(s),
        'sheet-copy-localized-en-and-both-chinese': all(
            all(strings.get(key, {}).get('localizations', {}).get(lang, {}).get('stringUnit', {}).get('value', '').strip()
                for lang in ('en', 'zh-Hans', 'zh-Hant'))
            for key in re.findall(r'AppLocalized\("([^"\\]+)"\)', sheet)),
        'both-menu-limits-keyed': toolbar.count('letcustomCompactRoundLimit:Int') >= 3 and 'lhs.customCompactRoundLimit==rhs.customCompactRoundLimit' in toolbar and 'customCompactRoundLimit:displayedCustomCompactRoundLimit' in c(s['navigation']),
        'cancel-dismiss-only': bool(cancel and cancel.group(1) == 'dismiss()'),
        'draft-state-save-only': '@Stateprivatevarselection:Int?' in sheet_code and '@StateprivatevarcustomText:String' in sheet_code and sheet_code.count('onSave(value)') == 1 and 'guardletvalue=valueToSaveelse{return}' in sheet_code,
        'global-getter-setter': 'get{CustomCompactRoundPolicy.value()}' in c(s['vm']) and 'set{CustomCompactRoundPolicy.setValue(newValue)}' in c(s['vm']) and '@AppStorage(CustomCompactRoundPolicy.settingsKey,store:.standard)' in c(s['view']),
        'positive-completion-fact-only': 'isSuccessfulTurnEnd==true' in adapter and '!message.isInterrupted' in adapter and 'RawMessage.isInternalBridgeText(text)' in adapter and 'case.toolUse' in adapter,
        'nullable-fact-defaults-and-db': 'varisSuccessfulTurnEnd:Bool?=nil' in c(s['message']) and 'varisSuccessfulTurnEnd:Bool?=nil' in c(s['raw']) and 'column:"successful_turn_end",definition:"INTEGER"' in c(s['schema']) and 'raw.isSuccessfulTurnEnd=msg.isSuccessfulTurnEnd' in c(s['persist']) and 'msg.isSuccessfulTurnEnd=isSuccessfulTurnEnd' in c(s['conversion']),
        'current-prompt-id-not-assistant-only': 'message.anchorId.uuidString' in adapter and 'anchor!=agentHistory[round.promptIndex].anchorId{break}' in anchor and 'excludingAssistantID' in anchor,
        'exact-db-anchor-no-new-prompt-fallback': 'historyAnchorMessageID:customRoundAnchor?.dbID' in loop and 'ifletexactID=historyAnchorMessageID' in exact and 'dbMessageId' in anchor,
        'queue-turn-end-refresh': refreshed(queue_blocks[0]),
        'queue-tool-gap-refresh': refreshed(queue_blocks[1]),
        'snapshot-mutable-not-frozen': bool(re.search(r'varcustomRoundSnapshot[:=]', loop)) and 'ifcheckCustomRounds{customRoundSnapshot=completedCustomCompactRounds()}' in loop and 'customRoundCheckPending=false' in loop,
        'token-and-95-independent': 'letrequiresRoundCompaction=requiresTurnCompaction||requiresCustomRoundCompaction' in loop and '(requiresRoundCompaction||contextPolicyAllowsAutoCompact())' in loop and 'AutoCompactTurnPolicy.shouldCompact(' in loop and 'varinLoopVerdict=checkContextBeforeSend(site:"in-loop")' in loop,
        'attempt-failure-throttled': 'customCompactRoundAttemptGate.begin(customRoundAttempt)' in loop and 'CustomCompactRoundPolicy.madeProgress(' in loop and 'customCompactRoundAttemptGate.begin(customCompactAttemptKey(' in loop and 'customCompactRoundAttemptGate.reset()' in c(s['compact']),
        'current-entry-effective-limit': 'checkCustomRounds?CustomCompactRoundPolicy.effectiveLimit(for:activeEntryId):0' in loop and loop.count('customCompactAttemptKey(limit:customRoundLimit,entryID:activeEntryId)') == 2,
        'model-sheet-identity-pinned': 'currentModel:{vm.resolveCurrentEntry()}' in c(s['view']) and 'entryID=entry?.id' in menu and 'CompactModelSection(draft:$modelDraft)' in sheet_code and 'setOverride(value,for:entryID)' in menu,
        'model-off-inherit-distinct': 'case.inheritDefault:value=nil' in menu and 'case.off:value=0' in menu and 'modelDraft.isValid?' in sheet_code and menu.count('modelDraft.save()') == 1,
        'model-localizations': all(all(strings.get(key, {}).get('localizations', {}).get(lang, {}).get('stringUnit', {}).get('value', '').strip() for lang in ('en','zh-Hans','zh-Hant')) for key in re.findall(r'AppLocalized\("([^"\\]+)"\)', s['menu'].split('private struct CompactModelSection: View')[1])),
        'revision-in-attempt-key': 'revision:CustomCompactRoundPolicy.attemptRevision(for:entryID)' in c(s['compact']),
    }

def runtime_labels(log, failed=False):
    summaries = re.findall(r'^registered assertions executed=(\d+), failures=(\d+)$', log, re.M)
    passes = re.findall(r'^PASS (.+)$', log, re.M)
    failures = re.findall(r'^FAIL (.+)$', log, re.M)
    if len(summaries) != 1:
        return None
    total, bad = map(int, summaries[0])
    if total == 0 or total != len(passes) + len(failures) or bad != len(failures):
        return None
    if not failed and bad:
        return None
    labels = Counter(passes + failures)
    if any(count != 1 for count in labels.values()):
        return None
    return labels

def run_swift(compiler, source, directory):
    directory.mkdir(parents=True, exist_ok=True)
    main, binary = directory / 'main.swift', directory / 'regression'
    main.write_text(source)
    result = subprocess.run([compiler, str(main), '-o', str(binary)], capture_output=True, text=True, timeout=180)
    (directory / 'compile.log').write_text(result.stdout + result.stderr)
    if result.returncode:
        return 'compile-failed', '', result.returncode, None
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
    log = result.stdout + result.stderr
    (directory / 'runtime.log').write_text(log)
    return ('passed' if result.returncode == 0 else 'runtime-failed'), log, 0, result.returncode

def mutations(source):
    return [
        ('strict-threshold', 'completedRounds >= key.limit', 'completedRounds > key.limit', 'gate exact N threshold'),
        ('last-reply-anchor', 'if prompt != nil && reply == nil { reply = index }', 'if prompt != nil { reply = index }', 'first qualified reply anchor'),
        ('duplicate-prompt', 'seen.insert(prompt.id).inserted', 'true', 'duplicate prompt ID counted once'),
        ('marker-only-progress', 'markerBefore != markerAfter && after < before', 'markerBefore != markerAfter', 'marker change without count decrease is no progress'),
        ('unknown-is-success', 'message.isSuccessfulTurnEnd == true', 'message.isSuccessfulTurnEnd != false', 'legacy nil success fact does not count'),
    ]

def execute_mutations(compiler, source, out, baseline_labels):
    results = []
    for name, before, after, label in mutations(source):
        result = dict(name=name, assertion=label, killed=False, compile_success=False)
        if source.count(before) != 1:
            result['status'] = 'invalid-mutant-source-match'
        else:
            status, log, compile_rc, runtime_rc = run_swift(compiler, source.replace(before, after), out / name)
            labels = runtime_labels(log, failed=True) if status == 'runtime-failed' else None
            result.update(status=status, compile_success=compile_rc == 0,
                          compile_returncode=compile_rc, runtime_returncode=runtime_rc,
                          complete_runtime_output=labels is not None,
                          killed=compile_rc == 0 and labels == baseline_labels and ('FAIL ' + label) in log.splitlines())
        results.append(result)
    return results

def protocol_self_tests(source, fixture):
    """Python-only evidence protocol checks; NEVER Swift runtime evidence."""
    valid = 'PASS named\nregistered assertions executed=1, failures=0\n'
    assert runtime_labels(valid) == Counter({'named': 1})
    invalid = ['', 'PASS named\n', 'registered assertions executed=0, failures=0\n',
               'PASS named\nregistered assertions executed=2, failures=0\n',
               'FAIL named\nregistered assertions executed=1, failures=0\n',
               'PASS named\nPASS named\nregistered assertions executed=2, failures=0\n',
               valid + 'registered assertions executed=1, failures=0\n']
    assert all(runtime_labels(log) is None for log in invalid)
    # Check mutation targets are real, unique production tokens and target
    # named fixture assertions before a compiler is even considered.
    for name, before, after, label in mutations(source):
        assert source.count(before) == 1, 'mutant target no longer unique: ' + name
        assert '"' + label + '"' in fixture, 'missing mutation assertion: ' + label
        assert before != after
    old.end_delimiter(old.mask('{' + source + '\n}'), 0)
    return dict(python_protocol_checks=8, registered_mutants=len(mutations(source)),
                swift_runtime_claims=0)

def main():
    ap = argparse.ArgumentParser(__doc__)
    ap.add_argument('--static-only', action='store_true')
    ap.add_argument('--require-swift', action='store_true')
    ap.add_argument('--evidence-dir', type=Path)
    args = ap.parse_args()
    out = args.evidence_dir or ROOT / '.build/custom-compact-rounds'
    out.mkdir(parents=True, exist_ok=True)
    manifest = dict(sources={}, fragments={}, static_checks={}, runtime_assertions=0,
                    mutation_kills=0, mutations=[], execution='not-started')
    manifest_path = out / 'manifest.json'
    try:
        old.parser_tests()
        s = {k: (ROOT / path).read_text() for k, path in PATHS.items()}
        manifest['sources'] = {k: dict(path=PATHS[k], sha256=sha(text), byte_length=len(text.encode()), char_length=len(text)) for k, text in s.items()}
        f = extract(s, manifest)
        fixture = (ROOT / FIXTURE).read_text()
        manifest['fixture'] = dict(path=FIXTURE, sha256=sha(fixture), byte_length=len(fixture.encode()))
        source = assemble(f, fixture)
        manifest['protocol_self_tests'] = protocol_self_tests(source, fixture)
        manifest['menu_structure_self_tests'] = unified_menu_self_tests(s)
        manifest['sheet_structure_self_tests'] = refined_sheet_self_tests(s)
        manifest['runner'] = dict(path=str(Path(__file__).relative_to(ROOT)), sha256=sha(Path(__file__).read_text()))
        manifest['extractor'] = dict(path='scripts/test_auto_compact_turns.py', sha256=sha(Path(old.__file__).read_text()))
        manifest['registered_mutants'] = [dict(name=n, assertion=label, replacement_count=source.count(before)) for n, before, after, label in mutations(source)]
        (out / 'main.swift').write_text(source)
        (out / 'fixture.swift').write_text(fixture)
        (out / 'fragments.json').write_text(json.dumps(f, indent=2))
        manifest['emitted_source'] = dict(path='main.swift', sha256=sha(source), byte_length=len(source.encode()))
        checks = static_checks(s, f)
        manifest['static_checks'] = checks
        static_log = ''.join(('PASS ' if ok else 'FAIL ') + name + '\n' for name, ok in checks.items())
        (out / 'static.log').write_text(static_log)
        print(static_log, end='')
        good = all(checks.values())
        compiler = shutil.which('swiftc')
        manifest['swift_available'] = compiler is not None
        manifest['swift_compiler'] = compiler
        if args.static_only:
            manifest['execution'] = 'SKIP Swift runtime (--static-only); no runtime/mutation claims'
            good = good and not args.require_swift
        elif compiler is None:
            manifest['execution'] = 'SKIP Swift runtime (swiftc unavailable); no runtime/mutation claims'
            good = good and not args.require_swift
        else:
            status, log, compile_rc, runtime_rc = run_swift(compiler, source, out / 'baseline')
            manifest.update(execution=status, baseline_compile_returncode=compile_rc, baseline_runtime_returncode=runtime_rc)
            labels = runtime_labels(log) if status == 'passed' else None
            good = good and labels is not None
            if labels is not None:
                manifest['runtime_assertions'] = sum(labels.values())
                manifest['mutations'] = execute_mutations(compiler, source, out, labels)
                manifest['mutation_kills'] = sum(m['killed'] for m in manifest['mutations'])
                good = good and manifest['mutation_kills'] >= 4 and all(m['killed'] for m in manifest['mutations'])
        if args.require_swift and (args.static_only or compiler is None):
            manifest['swift_requirement_failed'] = True
            print('FAIL --require-swift requires an actual Swift compile/run (not SKIP)')
        manifest['success'] = good
        (out / 'swift-status.log').write_text(manifest['execution'] + '\n')
    except (ValueError, AssertionError, OSError, subprocess.TimeoutExpired) as exc:
        manifest.update(success=False, execution='FAIL infrastructure', error=str(exc))
        print('FAIL infrastructure: ' + str(exc), file=sys.stderr)
        good = False
    finally:
        manifest_path.write_text(json.dumps(manifest, indent=2) + '\n')
    print(manifest['execution'])
    print(f"static_checks={len(manifest['static_checks'])} static_passes={sum(manifest['static_checks'].values())} runtime_assertions={manifest['runtime_assertions']} mutation_kills={manifest['mutation_kills']}")
    return 0 if good else 1

if __name__ == '__main__':
    sys.exit(main())
