// Tests for scripts/name-list.mjs, run as `node --test` (node's own runner, no install). The upload
// goes to a stand-in forge on 127.0.0.1.
import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, beforeEach, describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { inspect } from 'node:util'
import {
  buildList,
  digestLine,
  forgeRepository,
  formatList,
  ListError,
  parseList,
  pushList,
  translatePattern,
} from './name-list.mjs'
import { compile, findHits } from './name-match.mjs'

const SCRIPT = fileURLToPath(new URL('./name-list.mjs', import.meta.url))
const TOKEN = 'test-token'

// Every name here is invented.
const LIST = {
  names: [
    { find: 'Examplesite', mode: 'loose', category: 'site', alias: 'Qorvanelte' },
    { find: 'examplesite', mode: 'loose', category: 'site', alias: 'qorvanelte' },
    { find: 'Zorb', mode: 'loose', category: 'group', alias: 'Kelt' },
    { find: '203.0.113.7', mode: 'exact', category: 'address', alias: '' },
  ],
  allows: [
    { find: 'Examplesite', pattern: 'examplesite[[^\\p{L}\\p{N}_]_]*theme', flags: 'i', reason: 'a CSS class' },
    { find: 'zorb', pattern: 'zorb ball', flags: '', reason: 'a toy' },
  ],
}
const TEXT = formatList(LIST)

const rows = (...lines) => lines.map((fields) => [fields].flat().join('\t') + '\n').join('')

// What no message may hold: any part of a fixture's rows, or the token.
const UNSAYABLE = /examplesite|zorb|qorvanelte|kelt|203\.0|test-token/i

// Inspected, as a crash prints it: an error's cause shows there too.
const says = (message) => (error) => {
  assert.ok(error instanceof ListError, inspect(error))
  assert.equal(error.message, message)
  assert.equal(error.cause, undefined)
  assert.doesNotMatch(inspect(error), UNSAYABLE)
  return true
}

const LOOSE = 'a loose name needs letters or digits, and only ASCII ones'
const CONTROL = 'a field holds a control character'

describe('reading a list', () => {
  test('gives what was written', () => assert.deepEqual(parseList(TEXT), LIST))
  test('takes CRLF line ends', () => assert.deepEqual(parseList(TEXT.replaceAll('\n', '\r\n')), LIST))
  test('takes a last line with no end', () => assert.deepEqual(parseList(TEXT.replace(/\n$/, '')), LIST))

  test('skips comments and empty lines, and takes the rows in any order', () => {
    const [format, ...lines] = TEXT.trimEnd().split('\n')
    const names = lines.filter((line) => line.startsWith('name'))
    const allows = lines.filter((line) => line.startsWith('allow'))
    assert.deepEqual(parseList([format, '', ...allows, '# a comment\twith a tab', ...names].join('\n')), LIST)
  })

  const NAME = ['name', 'Examplesite', 'loose', 'site', 'Qorvanelte']
  for (const [what, row, problem] of [
    ['an unknown kind', ['Zorb', 'Zorb', 'loose', 'group', 'Kelt'], 'neither a name nor an allow row'],
    ['a kind every object inherits', ['constructor', 'Zorb', 'loose', 'group', 'Kelt'], 'neither a name nor an allow row'],
    ['a name row with a field too few', ['name', 'Zorb', 'loose', 'group'], 'expected 5 fields, found 4'],
    ['a name row with a field too many', ['name', 'Zorb', 'loose', 'group', 'Kelt', 'x'], 'expected 5 fields, found 6'],
    ['an allow row with a field too few', ['allow', 'Examplesite', 'x', 'a page'], 'expected 5 fields, found 4'],
    ['another mode', ['name', 'Zorb', 'Loose', 'group', 'Kelt'], 'the mode is neither loose nor exact'],
    ['a loose find with no letter or digit', ['name', '--', 'loose', 'group', 'Kelt'], LOOSE],
    ['a loose find with a letter outside ASCII', ['name', 'Zorb\u{e9}', 'loose', 'group', 'Kelt'], LOOSE],
    ['an empty loose find', ['name', '', 'loose', 'group', 'Kelt'], LOOSE],
    ['an empty exact find', ['name', '', 'exact', 'address', ''], 'an exact name is empty'],
    // A hit prints the category and the alias as they stand.
    ['a carriage return in a field', ['name', 'Zorb', 'loose', 'group\r', 'Kelt'], CONTROL],
    ['an escape in a category', ['name', 'Zorb', 'loose', 'gr\x1boup', 'Kelt'], CONTROL],
    ['a NUL in an alias', ['name', 'Zorb', 'loose', 'group', 'Kelt\0'], CONTROL],
    ['a delete in a find', ['name', 'Zo\x7frb', 'loose', 'group', 'Kelt'], CONTROL],
    ['a C1 control in a mode', ['name', 'Zorb', 'loose\u{85}', 'group', 'Kelt'], CONTROL],
    ['an escape in a kind', ['\x1bname', 'Zorb', 'loose', 'group', 'Kelt'], CONTROL],
    ['a backspace in a pattern', ['allow', 'Examplesite', 'examplesite\b', '', 'a page'], CONTROL],
    ['a bell in a reason', ['allow', 'Examplesite', 'examplesite', '', 'a page\x07'], CONTROL],
    ['a find that is there', NAME, 'the same find as name list, line 2'],
    ['a find that is there in another mode', ['name', 'Examplesite', 'exact', 'host', ''], 'the same find as name list, line 2'],
    ['an allow row for no name', ['allow', 'Kelt', 'kelt', '', 'a word'], 'no loose name has the key of this find'],
    ['an allow row with an empty find', ['allow', '', 'kelt', '', 'a word'], 'no loose name has the key of this find'],
    ['an allow row with no reason', ['allow', 'Examplesite', 'examplesite', '', ''], 'no reason is given'],
    ['an allow row with a blank reason', ['allow', 'Examplesite', 'examplesite', '', ' '], 'no reason is given'],
    ['a pattern that is none', ['allow', 'Examplesite', 'examplesite(', '', 'a page'], 'the pattern or its flags do not compile'],
    ['flags that are none', ['allow', 'Examplesite', 'examplesite', 'k', 'a page'], 'the pattern or its flags do not compile'],
  ]) {
    test(`refuses ${what} by its line`, () => {
      const third = rows('# name list, format 1', NAME, row)
      assert.throws(() => parseList(third), says(`name list, line 3: ${problem}`))
      const fifth = rows('# name list, format 1', NAME, '# a comment', '', row, ['allow', 'examplesite', 'x', '', 'x'])
      assert.throws(() => parseList(fifth), says(`name list, line 5: ${problem}`))
    })
  }

  test('refuses an allow row for an exact name', () => {
    const text = rows('# name list, format 1', ['name', 'Zorb', 'exact', 'host', ''], ['allow', 'Zorb', 'zorb', '', 'a toy'])
    assert.throws(() => parseList(text), says('name list, line 3: no loose name has the key of this find'))
  })

  test('refuses a list with no name', () => {
    const problem = says('name list, line 1: no row holds a name, so any text would pass')
    assert.throws(() => parseList('# name list, format 1\n'), problem)
    assert.throws(() => parseList(rows('# name list, format 1', ['allow', 'Zorb', 'zorb', '', 'a toy'])), problem)
  })

  test('refuses a text that does not open with the format', () => {
    for (const text of ['', TEXT.slice(TEXT.indexOf('\n') + 1), TEXT.replace('format 1', 'format 2'), '\n' + TEXT]) {
      assert.throws(() => parseList(text), says('name list, line 1: expected "# name list, format 1"'))
    }
  })
})

describe('translating a pattern', () => {
  const WORD = '[\\p{L}\\p{N}_]'
  const EDGE = `(?:(?<=${WORD})(?!${WORD})|(?<!${WORD})(?=${WORD}))`
  const NO_EDGE = `(?:(?<=${WORD})(?=${WORD})|(?<!${WORD})(?!${WORD}))`
  for (const [python, pattern, flags = ''] of [
    ['(?i)examplesite[\\W_]*theme', 'examplesite[[^\\p{L}\\p{N}_]_]*theme', 'i'],
    ['\\bzorb\\b', `${EDGE}zorb${EDGE}`],
    ['zorb\\B', `zorb${NO_EDGE}`],
    ['(?<![a-z0-9])zorb', '(?<![a-z0-9])zorb'],
    ['(?:a|(?=b)|(?!c)|(?<=d)|(e))+?', '(?:a|(?=b)|(?!c)|(?<=d)|(e))+?'],
    ['\\w\\W\\d\\D\\s\\S\\n\\t', `${WORD}[^\\p{L}\\p{N}_]\\p{Nd}\\P{Nd}\\s\\S\\n\\t`],
    ['[\\w\\d\\D\\s\\S\\n\\t]', `[${WORD}\\p{Nd}\\P{Nd}\\s\\S\\n\\t]`],
    // JavaScript's dot stops at more line breaks, and its end is only the very end.
    ['zorb.x$', 'zorb[^\\n]x(?=\\n?$)'],
    ['zorb\\.x\\$', 'zorb\\.x\\$'],
    // Python lets a backslash stand before any punctuation.
    ['zorb\\-\\ \\#x', 'zorb- #x'],
    ['\\(?i\\)', '\\(?i\\)'],
  ]) {
    test(`${JSON.stringify(python)} becomes ${JSON.stringify(pattern)}`, () => {
      assert.deepEqual(translatePattern(python), { pattern, flags })
    })
  }

  // Classes that JavaScript would refuse, nest, end elsewhere or subtract from.
  for (const [python, inside, outside] of [
    ['[ _-]', ' _-', '\\ax'],
    ['[-a]', '-a', '\\b'],
    ['[^-a]', 'b^', '-a'],
    ['[]a]', ']a', '\\['],
    ['[^]a]', 'b^', ']a'],
    ['[[a]', '[a', '\\]'],
    ['[/(){}|]', '/(){}|', '\\'],
    ['[!--]', '!,-', '.\\'],
    ['[!--z]', '!,-z', '.\\y'],
    ['[a-z-9]', 'amz-9', '0\\'],
    ['[a&&b]', 'a&b', '\\'],
    ['[a^]', 'a^', 'b\\'],
    ['[\\]\\-\\^\\\\]', ']-^\\', 'a'],
    ['[\\--/]', '-./', ',0\\'],
    ['[(?s)]', '(?s)', 'x'],
    ['[.$]', '.$', 'x\n'],
  ]) {
    test(`${JSON.stringify(python)} holds what it holds in Python`, () => {
      const { pattern, flags } = translatePattern(python)
      const whole = new RegExp(`^${pattern}$`, `v${flags}`)
      for (const character of inside) assert.match(character, whole)
      for (const character of outside) assert.doesNotMatch(character, whole)
    })
  }

  test('the text after a class is no part of it', () => {
    assert.equal(translatePattern('[]a]b.[^\\]]c').pattern, '[\\]a]b[^\\n][^\\]]c')
  })

  const GROUPS = ['(?s)x', 'a(?i)b', '(?i:a)', '(?-i:a)', '(?ix)a', '(?P<n>a)', '(?<n>a)', '(?>a)', '(?#a)', '(?i)(?i)a']
  const ESCAPES = ['\\Ax', 'x\\Z', '(a)\\1', '\\x41', '\\' + 'u0041', '\\0', '[\\b]', '[\\x41]', '[a-\\x7a]', '[\\Ba]']
  for (const [patterns, problem] of [
    [GROUPS, 'the pattern has a kind of group that is not carried over'],
    [ESCAPES, 'the pattern has an escape that is not carried over'],
    [['[a', '[]', '[^]', 'a[\\]'], 'the pattern has a character class with no end'],
    [['zorb(', 'a++', 'a{,3}', 'a{', 'a]', '*a', 'a\\', '[z-a]'], 'JavaScript does not compile the pattern'],
  ]) {
    for (const python of patterns) {
      test(`refuses ${JSON.stringify(python)}: ${problem}`, () => {
        assert.throws(() => translatePattern(python), says(problem))
      })
    }
  }
})

const TABLE = rows(
  '# the replacement table',
  ['find', 'replace', 'scope', 'category', 'note'],
  ['Examplesite', 'Qorvanelte', 'all', 'site', 'a site'],
  ['examplesite', 'qorvanelte', 'all', 'site-file', ''],
  '',
  ['ZORB', 'KELT', 'tests', 'group', 'another scope'],
  ['Zorb', 'Kelt', 'all', 'group', 'a group'],
  ['zorb page', 'kelt page', 'all', 'word', 'another category'],
  ['zorb', 'kelt', 'all', 'machine', 'a host name'],
)
const ALLOWED_HEADER = ['find', 'pattern', 'reason']
const ALLOWED = rows(
  ALLOWED_HEADER,
  ['EXAMPLE SITE', '(?i)examplesite[\\W_]*theme', 'a CSS class'],
  ['Kelt', 'kelt', 'a word that is no name'],
)
const EXTRAS = rows(
  ['find', 'mode', 'category', 'note'],
  ['203.0.113.7', 'exact', 'address', 'a server'],
  ['Zorb 2', 'loose', 'team-id', ''],
)
const BUILT = {
  names: [
    { find: 'Examplesite', mode: 'loose', category: 'site', alias: 'Qorvanelte' },
    { find: 'examplesite', mode: 'loose', category: 'site-file', alias: 'qorvanelte' },
    { find: 'Zorb', mode: 'loose', category: 'group', alias: 'Kelt' },
    { find: 'zorb', mode: 'loose', category: 'machine', alias: 'kelt' },
    { find: '203.0.113.7', mode: 'exact', category: 'address', alias: '' },
    { find: 'Zorb 2', mode: 'loose', category: 'team-id', alias: '' },
  ],
  allows: [
    { find: 'EXAMPLE SITE', pattern: 'examplesite[[^\\p{L}\\p{N}_]_]*theme', flags: 'i', reason: 'a CSS class' },
  ],
}

describe('building a list', () => {
  test('takes the table rows that are names, the extras, and the patterns for either', () => {
    assert.deepEqual(buildList({ table: TABLE, allowed: [ALLOWED], extras: EXTRAS }), BUILT)
  })

  test('takes CRLF line ends', () => {
    const [table, allowed, extras] = [TABLE, ALLOWED, EXTRAS].map((text) => text.replaceAll('\n', '\r\n'))
    assert.deepEqual(buildList({ table, allowed: [allowed], extras }), BUILT)
  })

  test('needs no extras, and takes more than one allowed file', () => {
    const more = rows(ALLOWED_HEADER, ['Zorb', 'zorb ball', 'a toy'])
    const { names, allows } = buildList({ table: TABLE, allowed: [ALLOWED, more] })
    assert.deepEqual(names, BUILT.names.slice(0, 4))
    assert.deepEqual(allows, [...BUILT.allows, { find: 'Zorb', pattern: 'zorb ball', flags: '', reason: 'a toy' }])
  })

  test('keeps the patterns of a loose extra, and none of an exact one', () => {
    const allowed = rows(ALLOWED_HEADER, ['zorb-2', 'zorb 2 ball', 'a toy'], ['203.0.113.7', 'x', 'x'])
    const { allows } = buildList({ table: TABLE, allowed: [allowed], extras: EXTRAS })
    assert.deepEqual(allows, [{ find: 'zorb-2', pattern: 'zorb 2 ball', flags: '', reason: 'a toy' }])
  })

  test('gives a list that reads back and finds what it should', () => {
    const built = parseList(formatList(buildList({ table: TABLE, allowed: [ALLOWED], extras: EXTRAS })))
    assert.deepEqual(built, BUILT)
    const text = 'Examplesite-Theme\nexample site\ntheZorb\n203.0.113.7\nzorbing'
    assert.deepEqual(findHits(Buffer.from(text), compile(built)).map(({ line }) => line), [2, 3, 4])
  })

  const table = (...lines) => ({ table: TABLE + rows(...lines) })
  const allowed = (...lines) => ({ allowed: [ALLOWED, rows(ALLOWED_HEADER, ...lines)] })
  const extras = (...lines) => ({ extras: EXTRAS + rows(...lines) })
  const nameless = rows(['find', 'replace', 'scope', 'category', 'note'], ['Zorb', 'Kelt', 'tests', 'group', ''])
  const TABLE_COLUMNS = 'expected the header find, replace, scope, category, note'
  const ALLOWED_COLUMNS = 'expected the header find, pattern, reason'
  const EXTRAS_COLUMNS = 'expected the header find, mode, category, note'
  const ESCAPE = 'the pattern has an escape that is not carried over'
  for (const [what, change, message] of [
    ['a table with another header', { table: TABLE.replace('scope\tcategory', 'category\tscope') }, `table, line 2: ${TABLE_COLUMNS}`],
    ['an empty table', { table: '' }, `table, line 1: ${TABLE_COLUMNS}`],
    ['an allowed file with another header', { allowed: [ALLOWED.replace('pattern', 'regex')] }, `allowed file 1, line 1: ${ALLOWED_COLUMNS}`],
    ['extras with another header', { extras: EXTRAS.replace('mode\t', '') }, `extras, line 1: ${EXTRAS_COLUMNS}`],
    ['a table row with a field too few', table(['Zorb 3', 'Kelt 3', 'all', 'group']), 'table, line 10: expected 5 fields, found 4'],
    ['an allowed row with a field too many', allowed(['Zorb', 'zorb', 'a toy', 'x']), 'allowed file 2, line 2: expected 3 fields, found 4'],
    ['an extras row with a field too few', extras(['Zorb 3', 'loose', 'team-id']), 'extras, line 4: expected 4 fields, found 3'],
    ['an allowed row with no reason', allowed(['Zorb', 'zorb', '']), 'allowed file 2, line 2: no reason is given'],
    ['no reason for what is no name', allowed(['Kelt', 'kelt', ' ']), 'allowed file 2, line 2: no reason is given'],
    ['a pattern that is not carried over', allowed(['Zorb', '\\Azorb', 'a toy']), `allowed file 2, line 2: ${ESCAPE}`],
    ['a bad pattern for what is no name', allowed(['Kelt', 'kelt(', 'x']), 'allowed file 2, line 2: JavaScript does not compile the pattern'],
    // Written as the last field of its row, it would be lost with the line's end.
    ['a table row with a carriage return', table(['Zorb 3', 'Kelt 3\r', 'all', 'group', '']), `table, line 10: ${CONTROL}`],
    ['an allowed row with one', allowed(['Zorb', 'zorb\r', 'a toy']), `allowed file 2, line 2: ${CONTROL}`],
    ['an extras row with one', extras(['Zorb 3', 'loose', 'team-id\r', '']), `extras, line 4: ${CONTROL}`],
    ['a table row with an escape', table(['Zorb 3', 'Kelt\x1b[2K 3', 'all', 'group', '']), `table, line 10: ${CONTROL}`],
    ['an allowed row with a NUL', allowed(['Zorb', 'zorb', 'a\0toy']), `allowed file 2, line 2: ${CONTROL}`],
    ['an extras row with a C1 control', extras(['Zorb 3', 'loose', 'team\u{9b}id', '']), `extras, line 4: ${CONTROL}`],
    ['a table name that is not ASCII', table(['Zorb\u{e9}', 'Kelt\u{e9}', 'all', 'group', '']), `table, line 10: ${LOOSE}`],
    ['an empty table name', table(['', '', 'all', 'group', '']), `table, line 10: ${LOOSE}`],
    ['a loose extra that is not ASCII', extras(['Zorb\u{e9}', 'loose', 'team-id', '']), `extras, line 4: ${LOOSE}`],
    ['an empty exact extra', extras(['', 'exact', 'address', '']), 'extras, line 4: an exact name is empty'],
    ['an extra of another mode', extras(['Zorb 3', 'word', 'team-id', '']), 'extras, line 4: the mode is neither loose nor exact'],
    ['a find twice in the table', table(['Zorb', 'Kelt', 'all', 'site', '']), 'table, line 10: the same find as table, line 7'],
    ['an extra that the table has', extras(['Zorb', 'exact', 'host', '']), 'extras, line 4: the same find as table, line 7'],
    // The extras alone would hide a table that has gone wrong.
    ['a table with no name', { table: nameless }, 'table, line 1: no row holds a name, so any text would pass'],
  ]) {
    test(`refuses ${what} by its file and line`, () => {
      assert.throws(() => buildList({ table: TABLE, allowed: [ALLOWED], extras: EXTRAS, ...change }), says(message))
    })
  }
})

describe('the digest line', () => {
  test('is the hash of the text, with the names and patterns counted', () => {
    const hash = createHash('sha256').update(TEXT).digest('hex').slice(0, 12)
    // Two of the four rows are case forms of one name.
    assert.equal(digestLine(TEXT), `name list: sha256 ${hash}, 3 names, 2 allowed patterns`)
  })

  test('is the same however the lines end', () => {
    const crlf = TEXT.replaceAll('\n', '\r\n')
    for (const text of [crlf, crlf.replace(/\r\n$/, ''), TEXT.replace(/\n$/, ''), TEXT + '\n\n', crlf + '\r\n']) {
      assert.equal(digestLine(text), digestLine(TEXT))
    }
  })

  test('differs for another list of the same size', () => {
    assert.notEqual(digestLine(TEXT.replace('a toy', 'a fad')), digestLine(TEXT))
  })

  test('is refused to a malformed list', () => {
    assert.throws(() => digestLine(TEXT + 'Zorb\n'), says('name list, line 8: neither a name nor an allow row'))
  })
})

let server
let forge
let requests
let answer
let scratch

before(async () => {
  server = createServer(async (req, res) => {
    let body = ''
    for await (const chunk of req.setEncoding('utf8')) body += chunk
    const { authorization, 'content-type': type } = req.headers
    requests.push({ method: req.method, url: req.url, authorization, type, body })
    if (answer.silent) return
    res.writeHead(answer.status, answer.headers)
    if (answer.endless) return res.write('{')
    // An error page may repeat what it was sent.
    res.end(answer.status === 204 ? undefined : body)
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  forge = `http://127.0.0.1:${server.address().port}`
  scratch = mkdtempSync(join(tmpdir(), 'name-list-test-'))
})

after(() => {
  server.close()
  // A failed test may leave a request that nothing else ends.
  server.closeAllConnections()
  rmSync(scratch, { recursive: true, force: true })
})

beforeEach(() => {
  requests = []
  answer = { status: 204 }
})

const upload = (repo) => ({
  method: 'PUT',
  url: `/api/v1/repos/${repo}/actions/secrets/NAME_LIST`,
  authorization: `token ${TOKEN}`,
  type: 'application/json',
  body: JSON.stringify({ data: TEXT }),
})

describe('the forge and the repository', () => {
  const RUNNER = { FORGEJO_SERVER_URL: 'http://runner.test:3000', FORGEJO_REPOSITORY: 'someone/else' }

  test('are the ones the runner names, unless FORGE_URL names another forge', () => {
    assert.deepEqual(forgeRepository(RUNNER), { forge: 'http://runner.test:3000', repo: 'someone/else' })
    assert.deepEqual(forgeRepository({ ...RUNNER, FORGE_URL: '' }), forgeRepository(RUNNER))
    const set = { ...RUNNER, FORGE_URL: 'https://e.test' }
    assert.deepEqual(forgeRepository(set), { forge: 'https://e.test', repo: 'someone/else' })
  })

  test('take an address with a slash at its end', () => {
    assert.equal(forgeRepository({ ...RUNNER, FORGE_URL: 'https://e.test/' }).forge, 'https://e.test')
  })

  // The token goes to the address, so a default would send one forge's token to another.
  test('are never guessed, for an empty variable neither', () => {
    const noForge = says('no forge to ask: set FORGE_URL to its address, or FORGEJO_SERVER_URL as a runner does')
    const noRepository = says('no repository to ask about: set FORGEJO_REPOSITORY to its owner/name')
    for (const none of [undefined, '']) {
      assert.throws(() => forgeRepository({ ...RUNNER, FORGE_URL: none, FORGEJO_SERVER_URL: none }), noForge)
      assert.throws(() => forgeRepository({ ...RUNNER, FORGEJO_REPOSITORY: none }), noRepository)
    }
  })
})

describe('uploading a list', () => {
  const push = (text, options) => pushList(text, { forge, repo: 'someone/else', token: TOKEN, ...options })
  const UNANSWERED = 'the upload got no usable answer: check the forge address, the token and the connection'

  test('sets the secret in one request', async () => {
    await push(TEXT)
    assert.deepEqual(requests, [upload('someone/else')])
  })

  for (const status of [401, 403, 500]) {
    test(`fails without the text when the forge answers ${status}`, async () => {
      answer = { status }
      await assert.rejects(push(TEXT), says(`the forge did not take the list: HTTP ${status}`))
    })
  }

  test('sends nothing when the list is malformed', async () => {
    await assert.rejects(push(TEXT + 'name\tZorb\n'), says('name list, line 8: expected 5 fields, found 2'))
    assert.deepEqual(requests, [])
  })

  test('does not take the list to another address', async () => {
    answer = { status: 307, headers: { location: '/elsewhere' } }
    await assert.rejects(push(TEXT), says(UNANSWERED))
    assert.equal(requests.length, 1)
  })

  test('fails without the token when a header cannot hold it', async () => {
    const token = `${TOKEN}\n${TOKEN}`
    await assert.rejects(push(TEXT, { token }), says(UNANSWERED))
    assert.deepEqual(requests, [])
  })

  test('fails when the forge address is none', async () => {
    await assert.rejects(push(TEXT, { forge: 'nowhere' }), says(UNANSWERED))
  })

  test('gives up after 30 seconds without an answer', { timeout: 10_000 }, async (t) => {
    answer = { silent: true }
    const real = AbortSignal.timeout.bind(AbortSignal)
    const { mock } = t.mock.method(AbortSignal, 'timeout', () => real(50))
    await assert.rejects(push(TEXT), says(UNANSWERED))
    assert.deepEqual(mock.calls.map((call) => call.arguments), [[30_000]])
  })
})

describe('the command', () => {
  // The gate and the CI runner set some of these, and each case needs its own.
  const OURS = /^(NAME_LIST|TAIYAKU_NAME_LIST|FORGE_URL|FORGEJO_.*|GIT_.*)$/
  const inherited = Object.fromEntries(Object.entries(process.env).filter(([name]) => !OURS.test(name)))

  function run(args, { env = {}, node = [] } = {}) {
    // A command still running after the timeout is killed, and then has no exit code.
    const options = { cwd: scratch, env: { ...inherited, FORGE_URL: forge, FORGEJO_REPOSITORY: 'someone/else', ...env }, timeout: 15_000 }
    return new Promise((resolve) => {
      execFile(process.execPath, [...node, SCRIPT, ...args], options, (error, stdout, stderr) => {
        resolve({ code: error === null ? 0 : error.code, stdout, stderr })
      })
    })
  }

  function put(name, content) {
    writeFileSync(join(scratch, name), content)
    return name
  }

  const read = (name) => readFileSync(join(scratch, name), 'utf8')
  const modeOf = (name) => (statSync(join(scratch, name)).mode & 0o777).toString(8)
  const refused = (result, stderr) => assert.deepEqual(result, { code: 2, stdout: '', stderr: stderr + '\n' })
  const inputs = (table = TABLE) => [
    ...['--table', put('table.tsv', table), '--allowed', put('allowed.tsv', ALLOWED)],
    ...['--allowed', put('more.tsv', ALLOWED), '--extras', put('extras.tsv', EXTRAS)],
  ]

  test('builds a list that only its owner can read, and digests it', async () => {
    assert.deepEqual(await run(['build', ...inputs(), '--out', 'new.txt']), { code: 0, stdout: '', stderr: '' })
    assert.deepEqual(parseList(read('new.txt')), { ...BUILT, allows: [...BUILT.allows, ...BUILT.allows] })
    assert.equal(modeOf('new.txt'), '600')
    const digest = await run(['digest', 'new.txt'])
    assert.deepEqual(digest, { code: 0, stdout: digestLine(read('new.txt')) + '\n', stderr: '' })
  })

  test('closes a list that others could read, and writes it anew', async () => {
    put('open.txt', 'x'.repeat(10_000))
    chmodSync(join(scratch, 'open.txt'), 0o644)
    assert.equal((await run(['build', ...inputs(), '--out', 'open.txt'])).code, 0)
    assert.equal(modeOf('open.txt'), '600')
    assert.equal(parseList(read('open.txt')).names.length, BUILT.names.length)
  })

  test('refuses a bad table without its content, and writes nothing', async () => {
    const result = await run(['build', ...inputs(TABLE + 'Zorb 3\tKelt 3\n'), '--out', 'none.txt'])
    refused(result, 'table, line 10: expected 5 fields, found 2')
    assert.equal(existsSync(join(scratch, 'none.txt')), false)
  })

  test('refuses a file that it cannot read or write', async () => {
    refused(await run(['digest', 'absent.txt']), 'absent.txt: ENOENT')
    refused(await run(['build', ...inputs(), '--out', 'absent/list.txt']), 'absent/list.txt: ENOENT')
    // Read with replacement characters, a name would change and never match.
    put('latin1.txt', Buffer.from(TEXT.replace('a toy', 'a t\u{f6}y'), 'latin1'))
    refused(await run(['digest', 'latin1.txt']), 'latin1.txt: not UTF-8')
  })

  test('uploads a list and prints its digest line', async () => {
    const file = put('list.txt', TEXT)
    const result = await run(['push', file], { env: { FORGEJO_TOKEN: TOKEN } })
    assert.deepEqual(result, { code: 0, stdout: digestLine(TEXT) + '\n', stderr: '' })
    assert.deepEqual(requests, [upload('someone/else')])
  })

  test('uploads nothing when it is not told the forge or the repository', async () => {
    const file = put('list.txt', TEXT)
    const env = { FORGEJO_TOKEN: TOKEN }
    const noForge = 'no forge to ask: set FORGE_URL to its address, or FORGEJO_SERVER_URL as a runner does'
    refused(await run(['push', file], { env: { ...env, FORGE_URL: '' } }), noForge)
    const noRepository = 'no repository to ask about: set FORGEJO_REPOSITORY to its owner/name'
    refused(await run(['push', file], { env: { ...env, FORGEJO_REPOSITORY: '' } }), noRepository)
    assert.deepEqual(requests, [])
  })

  test('refuses to upload without a token, or a malformed list', async () => {
    refused(await run(['push', put('list.txt', TEXT)]), 'FORGEJO_TOKEN is not set')
    const result = await run(['push', put('list.txt', TEXT + 'Zorb\n')], { env: { FORGEJO_TOKEN: TOKEN } })
    refused(result, 'name list, line 8: neither a name nor an allow row')
    assert.deepEqual(requests, [])
  })

  test('prints no digest line when the upload fails', async () => {
    answer = { status: 500 }
    const result = await run(['push', put('list.txt', TEXT)], { env: { FORGEJO_TOKEN: TOKEN } })
    refused(result, 'the forge did not take the list: HTTP 500')
  })

  test('ends once the forge has answered, though the answer goes on', async () => {
    const env = { FORGEJO_TOKEN: TOKEN }
    const file = put('list.txt', TEXT)
    answer = { status: 201, endless: true }
    assert.deepEqual(await run(['push', file], { env }), { code: 0, stdout: digestLine(TEXT) + '\n', stderr: '' })
    answer = { status: 403, endless: true }
    refused(await run(['push', file], { env }), 'the forge did not take the list: HTTP 403')
  })

  test('shows its usage for any other arguments', async () => {
    const table = ['--table', put('table.tsv', TABLE)]
    const allowed = ['--allowed', put('allowed.tsv', ALLOWED)]
    const out = ['--out', 'none.txt']
    for (const args of [
      [],
      ['toString', 'list.txt'],
      ['digest'],
      ['push', 'list.txt', 'list.txt'],
      ['build', ...table, ...allowed],
      ['build', ...table, ...out],
      ['build', ...allowed, ...out],
      ['build', ...table, ...allowed, ...out, '--extra', 'x'],
      ['build', ...table, ...allowed, ...out, 'x'],
      ['build', ...table, ...allowed, '--out'],
    ]) {
      const result = await run(args)
      assert.deepEqual([result.code, result.stdout], [2, ''], args.join(' '))
      assert.match(result.stderr, /^usage: name-list\.mjs build .*\n.* digest <file>\n.* push <file>\n$/, args.join(' '))
    }
    assert.equal(existsSync(join(scratch, 'none.txt')), false)
  })

  test('shows only the kind of an error that it did not expect', async () => {
    // The engine quotes a pattern in its errors, so this one stands for any that nothing foresaw.
    const broken = "RegExp.escape = (find) => { throw new SyntaxError('Invalid regular expression: ' + find) }"
    const node = ['--import', `data:text/javascript,${encodeURIComponent(broken)}`]
    refused(await run(['digest', put('list.txt', TEXT)], { node }), 'name-list.mjs failed: SyntaxError')
  })
})
