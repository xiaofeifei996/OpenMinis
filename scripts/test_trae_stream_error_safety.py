#!/usr/bin/env python3
"""Source-level privacy guard; not a substitute for the Swift runtime suite."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'src/ios/Providers/Trae/TraeStreamDialect.swift').read_text()
tests = (ROOT / 'scripts/trae-international-tests/main.swift').read_text()
checks = 0


def check(condition, message):
    global checks
    if not condition:
        raise AssertionError(message)
    checks += 1
    print('PASS:', message)


start = source.index('private enum TraeStreamError {')
end = source.index('struct TraeStreamState {', start)
classifier = source[start:end]
check(source.count('errorChunk(TraeStreamError.message(root))') == 1,
      'direct translator uses the privacy classifier')
check(source.count('throw LLMError.providerError(message: TraeStreamError.message(json))') == 1,
      'stateful normalizer uses the same privacy classifier')
check('body.prefix(240)' not in source and 'Trae answered \\(status)' not in source,
      'queue refusals never echo an upstream body excerpt')
check('Trae code \\' not in source and 'errorChunk("Trae \\' not in source,
      'direct errors never interpolate vendor messages')
descriptions = re.findall(r'^\s*description = "(.*)"$', classifier, re.MULTILINE)
check(len(descriptions) >= 8 and all('\\(' not in value for value in descriptions),
      'every displayed description is a fixed string, not untrusted data')
check('root["code"] as? Int' in classifier and '(0...999_999).contains(code)' in classifier,
      'only bounded numeric business codes may be displayed')
check('depth < 5' in classifier and 'markers.count < 24' in classifier
      and 'text.prefix(4096)' in classifier and 'array.prefix(8)' in classifier,
      'inspection has explicit nesting, collection and string bounds')
check('reasoning_effort=high is incompatible with thinking=disabled' in classifier,
      'observed reasoning conflict has a specific safe description')
check('let state = try stateMessage(root, event: event)' in tests
      and 'let direct = try directMessage(root, event: event)' in tests
      and 'state == direct' in tests,
      'Swift fixtures compare both real parser entry points')
check('PRIVATE-CREDENTIAL-DO-NOT-DISPLAY' in tests
      and '!state.contains(privateValue)' in tests
      and '!state.contains("Cloud-IDE-JWT")' in tests,
      'Swift fixtures assert that sentinel credentials never reach errors')
check('String(repeating: privateValue, count: 4096)' in tests,
      'Swift fixtures include oversized upstream messages')
check('testSafeRefusalMessages()' in tests[tests.index('private func runAll()'):],
      'privacy fixtures are invoked by the existing runtime suite')
print(f'{checks} static privacy checks passed. Swift runtime execution is separate.')
