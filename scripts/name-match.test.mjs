// Tests for scripts/name-match.mjs, run as `node --test` (node's own runner, no install).
import assert from 'node:assert/strict'
import { describe, test } from 'node:test'
import { inspect } from 'node:util'
import { compile, findHits, keyOf, MatchError, unescape } from './name-match.mjs'

// The two characters that open a UTF-16 escape in source text.
const U = '\\u'

describe('undoing escapes', () => {
  for (const [input, want] of [
    ['Ex&amp;Zorb', 'Ex&Zorb'],
    ['Ex&ampZorb', 'Ex&Zorb'],
    // What the first round leaves starts with the legacy name "amp" again.
    ['Ex&amp;ample', 'Ex&le'],
    ['Ex&ampample', 'Ex&le'],
    ['Ex&nbsp;ample', 'Ex\u{a0}ample'],
    ['Ex&eacute;x', 'Ex&eacute;x'],
    // A name every object inherits is not an entity.
    ['&constructor', '&constructor'],
    ['&#69;x&#x61;mple', 'Example'],
    ['&#0;', '\u{fffd}'],
    ['&#xD800;', '\u{fffd}'],
    ['&#x110000;', '\u{fffd}'],
    ['&#x80;', '\u{20ac}'],
    ['&#x9f;', '\u{178}'],
    ['a&#1;&#xFDD0;&#x1FFFE;b', 'ab'],
    [`a${U}0045b`, 'aEb'],
    [`${U}d83d${U}de00`, '\u{1F600}'],
    [`${U}d83dx`, '\u{fffd}x'],
    [`${U}{45}`, 'E'],
    ['\\x45', 'E'],
    ['\\105', 'E'],
    [`${U}{110000}`, ' '],
    ['a\\nb', 'a b'],
    ['\\q', 'q'],
    ['\\\u{2028}', '\u{2028}'],
    ['Ex%61mple', 'Example'],
    ['%E2%80%8B', '\u{200b}'],
    ['%ff', '\u{fffd}'],
    ['%EF%BB%BF', '\u{feff}'],
    ['%2561', 'a'],
    ['&amp;#69;', 'E'],
    [`%${'25'.repeat(6)}61`, '%2561'],
    ['a&#10;b', 'a b'],
    ['a%0Ab', 'a b'],
    [`a${U}000Ab`, 'a b'],
    ['a\nb', 'a\nb'],
  ]) {
    test(`${JSON.stringify(input)} reads ${JSON.stringify(want)}`, () => assert.equal(unescape(input), want))
  }
})

// Every name here is invented. A home path or a tailnet host is put together as the test runs, or
// this file would fail the check it tests.
const LIST = {
  names: [
    { find: 'Examplesite', mode: 'loose', category: 'site', alias: 'Qorvanelte' },
    { find: 'examplesite', mode: 'loose', category: 'site', alias: 'qorvanelte' },
    { find: 'Zorb', mode: 'loose', category: 'group', alias: 'Kelt' },
    { find: '203.0.113.7', mode: 'exact', category: 'address', alias: '' },
  ],
  allows: [
    { find: 'Examplesite', pattern: 'examplesite[[^\\p{L}\\p{N}_]_]*theme', flags: 'i', reason: 'a CSS class' },
  ],
}
const COMPILED = compile(LIST)
const HOME = '/home/'
const USERS = '/Users/'
const PROJECT = '-home-'
const MAC_PROJECT = '-Users-'
const TAILNET = '.ts' + '.net'

// Each hit as its line, its rule and the name's index.
function found(data, compiled = COMPILED) {
  return findHits(Buffer.from(data), compiled).map(({ line, rule, name }) => [line, rule, name].join(' ').trim())
}

// Bytes that are not UTF-8 text.
const bytes = (latin1) => Buffer.from('\xff' + latin1, 'latin1')

function finds(want, inputs, compiled) {
  for (const input of inputs) {
    const title = `${JSON.stringify(input.toString())} gives ${JSON.stringify(want)}`
    test(title, () => assert.deepEqual(found(input, compiled), want))
  }
}

describe('the key of a name', () => {
  for (const [find, want] of [
    ['Examplesite', 'examplesite'],
    ['Example Site_2.0', 'examplesite20'],
    ['Zorb\u{e9}!', 'zorb\u{e9}'],
    ['--', ''],
  ]) {
    test(`${JSON.stringify(find)} has the key ${JSON.stringify(want)}`, () => assert.equal(keyOf(find), want))
  }
})

describe('a long name', () => {
  finds(
    ['1 name 0'],
    [
      'EXAMPLE-SITE',
      'Example_Site',
      'Ex.am.ple site',
      'Example\u{200b}site',
      'Example\u{a0}site',
      // A combining mark that case folding would turn into a letter.
      'Example\u{345}site',
      'Example%20site',
      'Example&nbsp;site',
      `Ex${U}0061mplesite`,
      'myexamplesites',
      'Example\n// site',
      'Example\n\n\n\nsite',
    ],
  )
  finds([], ['Example\u{e9}site', 'Example\u{4e2d}site', 'Example 2 site', 'Examplesit'])
})

describe('a short name', () => {
  finds(['1 name 2'], ['zorb', 'Zorb2', '2zorb', 'theZorb', 'HTMLZorbParser', 'Z O R B', 'Z-o-r-b', '\u{e9}zorb'])
  finds([], ['zorbing', 'ZORBing', 'abzorbcd', 'thezorb', 'THEZORB'])

  const loose = (find) => ({ find, mode: 'loose', category: 'group', alias: '' })
  const fiveAndSix = compile({ names: [loose('Zorb K'), loose('Zorb Ke')], allows: [] })
  finds(['1 name 1'], ['azorbkea'], fiveAndSix)
})

describe('bytes that are not text', () => {
  finds(['1 name 2'], [bytes('z\0o\0r\0b\0'), bytes('Zorb'), 'z\0o\0r\0b\0'])
  finds([], [bytes('Z O R B'), '\0Z O R B', bytes('abzorbcd')])
  finds(['1 name 0'], [bytes('Example site')])
  finds(['1 name 3'], [bytes('203.0.113.7')])
  finds([], [bytes('examplesite-theme')])
})

describe('an exact name', () => {
  finds(['1 name 3'], ['203.0.113.7', 'at 203.0.113.7.', '203.0.113.7:8080', '203%2E0.113.7'])
  finds([], ['203.0.113.70', '1203.0.113.7', '203.0.113.7.5', '5.203.0.113.7', 'a203.0.113.7', '203 0 113 7', '203x0x113x7'])

  finds(['2 name 3'], ['203x0x113x7\n203.0.113.7'])

  // The text searched for a loose name's key keeps only ASCII letters and digits.
  const accented = compile({ names: [{ find: 'Zorb\u{e9}', mode: 'exact', category: 'host', alias: '' }], allows: [] })
  finds(['1 name 0'], ['at Zorb\u{e9}.', 'at Zorb&#233;.'], accented)
  finds(['2 name 0'], ['zorb\u{e9}\nZorb\u{e9}'], accented)
  finds([], ['zorb\u{e9}', 'Zorb'], accented)
})

describe('an allowed pattern', () => {
  finds([], ['examplesite-theme', 'Examplesite Theme'])
  finds(['1 name 0'], ['Examplesite page', 'a theme for examplesite'])
  finds(['2 name 0'], ['examplesite-theme\nexamplesite'])

  const partly = compile({ ...LIST, allows: [{ find: 'examplesite', pattern: 'site-theme', flags: '', reason: 'x' }] })
  finds(['1 name 0'], ['examplesite-theme'], partly)

  // Each matches as its flags say, and a name may end where its allowed text does.
  const allow = (pattern) => ({ find: 'Examplesite', pattern, flags: '', reason: 'x' })
  const several = compile({ ...LIST, allows: [allow('my-examplesite'), allow('examplesite-page')] })
  finds([], ['my-examplesite', 'examplesite-page'], several)
  finds(['1 name 0'], ['my-EXAMPLESITE'], several)

  const another = compile({ ...LIST, allows: [{ find: 'Zorb', pattern: '.*', flags: '', reason: 'x' }] })
  finds(['1 name 0'], ['Zorb Examplesite'], another)

  const nameless = compile({ ...LIST, allows: [{ find: 'Kelt', pattern: '.*', flags: '', reason: 'x' }] })
  finds(['1 name 0'], ['Examplesite'], nameless)
})

describe('a home path', () => {
  finds(
    ['1 home'],
    [
      HOME + 'bob',
      USERS + 'bob',
      '%2Fhome%2F' + 'bob',
      HOME + 'x.bob',
      HOME + 'x-bob',
      HOME + 'alice:' + HOME + 'bob',
    ],
  )
  finds(['3 home'], [Buffer.from('\x89PNG\r\n\x1a\n' + HOME + 'bob', 'latin1')])
  finds(
    [],
    ['alice', 'someone', 'x', 'me', 'taiyaku', 'cirunner'].map((user) => HOME + user),
  )
  finds([], ['/Users/me', '/home/alice/x', 'in /home/alice.', '/-home-alice-projects', 'C:\\Users\\me\\x'])
  finds([], ['/home/<user>', '/-home-<user>-projects', '~/projects'])

  // Undoing its escapes makes two of these the start of a path: the raw text has a letter there.
  const STARTS = [' ', '\t', 'file://', 'host:', '"', "'", '`', '(', '[', '{', '<', '>', '=', ',', '/', '-', '\\n', '%20']
  finds(['1 home'], STARTS.flatMap((start) => [start + HOME + 'bob', start + USERS + 'bob']))
  finds(['1 home'], ['a%2Fb%0A%2Fhome%2F' + 'bob', 'a\\/b \\/home\\/' + 'bob'])
  // A shell's default, a systemd file that may be missing, and a line that a diff removes.
  finds(['1 home'], ['${BOOKS:-' + HOME + 'bob/books}', 'EnvironmentFile=-' + HOME + 'bob/.env'])
  finds(['2 home'], [' kept\n-' + HOME + 'bob/books'])

  // Further down a path or a URL, a directory of this name is an ordinary one.
  const INSIDE = ['a', 'Z', '0', '\u{e9}', '\u{4e2d}', '.', '_', '~']
  finds([], INSIDE.flatMap((before) => [before + HOME + 'bob', before + USERS + 'bob']))
  finds(
    [],
    [
      'src/pages/home/Library.tsx',
      '"./home/Foo"',
      'https://example.com/home/dashboard',
      'https://api.example.com/Users/123',
      '..%2Fhome%2F' + 'bob',
    ],
  )

  const HOLDERS = [
    ['/var', HOME],
    ['/export', HOME],
    ['/mnt/c', USERS],
    ['/c', USERS],
    ['/D', USERS],
    ['/Volumes/A Disk', USERS],
    ['/System/Volumes/Data', USERS],
  ]
  finds(['1 home'], HOLDERS.map(([holder, homes]) => holder + homes + 'bob'))
  finds([], HOLDERS.map(([holder, homes]) => holder + homes + 'alice'))
  finds([], HOLDERS.map(([holder, homes]) => 'src' + holder + homes + 'bob'))
  finds([], ['/srv' + HOME + 'bob', ...['/mnt/a/b', '/mnt/a\nb', '/Volumes/a/b', '/Volumes/a\nb'].map((at) => at + USERS + 'bob')])
  finds([], ['/cd' + USERS + 'bob', '/1' + USERS + 'bob', '/c' + HOME + 'bob'])

  // A compiler takes a path with nothing between it and the flag.
  const FLAGGED = ['-I' + HOME, '-L' + USERS, '-f/var' + HOME, '-I/c' + USERS]
  finds(['1 home'], FLAGGED.flatMap((homes) => ['', ' ', '"', '\\n'].map((before) => before + homes + 'bob/include')))
  finds([], FLAGGED.map((homes) => homes + 'alice/include'))
  finds([], [...INSIDE, '-'].map((before) => before + '-I' + HOME + 'bob'))
  finds([], ['web-a/home/List', '-ab' + HOME + 'bob', '-1' + HOME + 'bob', '-\u{e9}' + HOME + 'bob'])

  // Each program that quotes a path may double its backslashes again.
  const WINDOWS = ['C:\\Users\\', 'C:\\\\Users\\\\', 'c:\\users\\', 'D:\\USERS\\', 'C:' + '\\'.repeat(8) + 'Users' + '\\'.repeat(8)]
  finds(['1 home'], WINDOWS.map((homes) => homes + 'bob'))
  finds([], WINDOWS.map((homes) => homes + 'alice'))

  // The name an agent gives a project's directory: its path, with hyphens for the slashes.
  const PROJECTS = [PROJECT, MAC_PROJECT]
  const BESIDE = ['', '/', ' ', '`', '"', '(', '_', '\\n']
  finds(['1 home'], PROJECTS.flatMap((project) => BESIDE.map((before) => before + project + 'bob-projects')))
  finds(['1 home'], PROJECTS.map((project) => project + 'bob'))
  finds([], PROJECTS.flatMap((project) => ['a', 'Z', '0', '\u{e9}', '-'].map((before) => before + project + 'bob')))
  finds([], ['var(--home-grid)', 'take-home-pay', '-Users-me-projects', '`-home-x-y`'])

  // A letter is one in any script.
  const HOMES = [HOME, USERS, 'C:\\Users\\', PROJECT, MAC_PROJECT]
  finds(['1 home'], HOMES.flatMap((homes) => ['\u{e9}ric', '\u{674e}', '\u{663}'].map((user) => homes + user)))
  finds(['1 home'], [HOME + 'x\u{e9}', HOME + 'x.\u{e9}', HOME + 'me\u{301}lanie', PROJECT + 'x\u{e9}-projects'])
})

describe('a tailnet host', () => {
  finds(
    ['1 tailnet'],
    ['box.tail1234' + TAILNET, 'https://BOX' + TAILNET.toUpperCase() + '/x', 'box' + TAILNET + '.', 'box%2Ets' + '%2Enet'],
  )
  finds(['1 tailnet'], ['\u{e9} box' + TAILNET, bytes('box' + TAILNET)])
  finds([], ['*' + TAILNET, '<label>' + TAILNET, 'box' + TAILNET + 'work', 'box' + TAILNET + '-x', 'boxts' + '.net'])
})

describe('where a hit is', () => {
  finds(['3 name 0'], ['a\nb\nExamplesite\nc'])
  // A line break written as an escape is no line of the file.
  finds(['2 name 0'], ['a\nb%0Ac\\nExample%0Asite'])
  finds(['1 name 0', '1 name 2'], ['Zorb Examplesite'])
  finds(['1 name 0'], ['Examplesite, examplesite & EXAMPLESITE'])
  finds(
    ['1 name 0', '1 name 3', '2 name 2', '2 home', '3 name 0'],
    ['Examplesite 203.0.113.7\nzorb ' + HOME + 'bob\nexamplesite'],
  )

  test('a view into a larger buffer is read from where it starts', () => {
    const inside = new Uint8Array(Buffer.from('a\nZorb')).subarray(2)
    assert.deepEqual(findHits(inside, COMPILED), [{ line: 1, rule: 'name', name: 2, matched: 'Zorb' }])
  })

  test('a hit on a name holds the text that matched, its escapes undone', () => {
    const matched = (text) => findHits(Buffer.from(text), COMPILED).map((hit) => hit.matched)
    assert.deepEqual(matched('an examplesite'), ['examplesite'])
    assert.deepEqual(matched('EXAMPLE-SITE'), ['EXAMPLE-SITE'])
    assert.deepEqual(matched('Ex%61mplesite'), ['Examplesite'])
    assert.deepEqual(matched('examplesite Examplesite'), ['examplesite'])
  })
})

describe('a list that cannot be compiled', () => {
  const name = (find, mode = 'loose') => ({ find, mode, category: 'site', alias: '' })
  const allow = (pattern, flags = '') => ({ find: 'Examplesite', pattern, flags, reason: 'x' })
  for (const [what, list, row] of [
    ['a pattern that is none', { ...LIST, allows: [...LIST.allows, allow('kelt(')] }, 'allow row 1'],
    ['flags that are none', { ...LIST, allows: [allow('kelt', 'k')] }, 'allow row 0'],
    ['a loose name with no letter or digit', { names: [name('Kelt'), name('--')], allows: [] }, 'name row 1'],
    ['a loose name with a letter outside ASCII', { names: [name('K\u{e9}lt')], allows: [] }, 'name row 0'],
    ['an empty exact name', { names: [name('', 'exact')], allows: [] }, 'name row 0'],
  ]) {
    test(`${what} is refused by its row alone`, () => {
      assert.throws(
        () => compile(list),
        // Inspected, as a crash prints it: an error's cause shows there too.
        (error) => error instanceof MatchError && error.message.startsWith(row) && !/k[e\u{e9}]lt/iu.test(inspect(error)),
      )
    })
  }
})

describe('a long run that a pattern could read again and again', () => {
  const spaces = ' '.repeat(300_000)
  for (const [what, text, want] of [
    ['separators inside a name', `E${spaces}\nZ${spaces}\nExamplesite Zorb`, ['3 name 0', '3 name 2']],
    ['labels of a host', '1.'.repeat(150_000), []],
    ['slashes', '/'.repeat(300_000), []],
    ['hyphens', '-'.repeat(300_000), []],
    ['directories called home', 'a/home'.repeat(50_000), []],
    ['mounts with no home in them', '/mnt/a'.repeat(50_000), []],
    ['drives with no home in them', '/c'.repeat(150_000), []],
    ['flags with no home after them', '-I/'.repeat(100_000), []],
    ['hyphens before a slash', '-/'.repeat(150_000), []],
    ['backslashes after a drive', 'C:\\Users' + '\\'.repeat(300_000), []],
  ]) {
    test(`${what} are searched in linear time`, () => {
      const start = performance.now()
      assert.deepEqual(found(text), want)
      // Milliseconds in linear time, and well over this in quadratic time.
      assert.ok(performance.now() - start < 5000)
    })
  }
})
