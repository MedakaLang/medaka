// search_answers.mjs — queries whose answer no word match finds: symbols, and
// what Medaka does instead of a feature that another language has.
//
// Each row is [queries, answers]. A query is compared by its words, so case,
// plurals and "how do I …" do not matter. Each answer is an address on the site, a
// library name with its module (`core.each`), or a list of these of which the first
// that exists is taken (a page that is still to be written may come first).
// build_search_index.mjs refuses a row with an answer that is not on the site, so a
// renamed heading is found at build time.

const LOOPS = 'guide/06-working-with-data#map-filter-and-fold';
const OPTION = 'guide/04-data-modeling#option-and-result-instead-of-null-and-exceptions';
const IDIOMS = ['guide/from-python#python-and-shell-idioms-in-medaka', 'guide/11-writing-scripts#python-and-shell-idioms-in-medaka'];
const OPERATORS = 'reference/syntax#operators';

export const ANSWERS = [
  // ── symbols ──
  [['=>'], ['reference/syntax#lambdas', 'guide/03-functions#lambdas', 'guide/05-interfaces#constraints-in-a-signature', 'reference/syntax#match-patterns']],
  [['->'], ['reference/syntax#type-annotations-signatures']],
  [['|>', '>>', '<<', '$'], ['guide/03-functions#pipes-composition-and-sections', OPERATORS]],
  [['&&', '||', '==', '/=', '!=', '<', '>', '<=', '>=', '+', '-', '*', '/', '%', '::', '++', '.'], [OPERATORS, 'reference/syntax#precedence-and-grouping']],
  [['!', ':='], ['reference/syntax#refs', 'guide/02-expressions#mutable-state-goes-in-a-ref']],
  [['<-'], ['reference/syntax#do-notation-do-keyword-required', 'guide/08-do-and-thenables']],
  [['..', '..='], ['reference/syntax#ranges']],
  [['{', '}', '{}', '{ }'], ['reference/syntax#records', 'reference/syntax#map-set-literals', 'reference/syntax#string-interpolation']],
  [['\\{', '\\{}', '\\{ }'], ['reference/syntax#string-interpolation']],
  [['[', ']', '[]'], ['reference/syntax#literals', 'reference/syntax#ranges']],
  [['|'], ['reference/syntax#data-types', 'reference/syntax#or-patterns']],
  [['@', '_'], ['reference/syntax#match-patterns', 'reference/syntax#attributes']],
  [['--', '{-', '-}', '//', '#', '/*'], ['reference/syntax#comments']],
  [['\\'], ['reference/syntax#lambdas']],
  [['`', '``'], ['reference/syntax#removed-do-not-use']],

  // ── what other languages have ──
  [['null', 'none', 'nil', 'undefined', 'optional', 'nullable', 'null pointer'], [OPTION, 'core.Option']],
  [['exception', 'throw', 'raise', 'try', 'catch', 'except', 'try catch', 'try except', 'error handling', 'handle error'],
    [OPTION, 'guide/08-do-and-thenables#result-and-the-running-example', 'core.Result']],
  [['for', 'for loop', 'while', 'while loop', 'loop', 'foreach', 'iterate', 'iteration'],
    ['core.each', LOOPS, IDIOMS]],
  [['list comprehension', 'comprehension', 'array comprehension', 'dict comprehension'], [LOOPS, IDIOMS, 'core.filterMap']],
  [['break', 'continue'], ['core.foldThen', LOOPS]],
  [['monad', 'functor', 'applicative'], ['guide/08-do-and-thenables', 'advanced/interfaces-3-thenable', 'guide/haskell-ocaml-delta']],
  [['do', 'do block', 'do notation'], ['reference/syntax#do-notation-do-keyword-required', 'guide/08-do-and-thenables', 'guide/07-effects-and-io#what-do-is-not']],
  [['trait', 'typeclass', 'type class', 'protocol', 'abstract class', 'overloading'], ['guide/05-interfaces', 'reference/syntax#interfaces-implementations']],
  [['class', 'object', 'struct', 'dataclass'], ['guide/04-data-modeling#records-a-bundle-of-named-fields', 'reference/syntax#records', 'guide/05-interfaces']],
  [['enum', 'union', 'tagged union', 'sum type', 'algebraic data type', 'adt', 'variant'], ['guide/04-data-modeling#sum-types-one-of-several-alternatives', 'reference/syntax#data-types']],
  [['switch', 'case', 'pattern matching', 'match'], ['guide/04-data-modeling#pattern-matching-takes-values-apart', 'reference/syntax#match-patterns']],
  [['else', 'elif', 'else if', 'if', 'conditional', 'ternary'], ['reference/syntax#control-flow', 'guide/03-functions#guards']],
  [['variable', 'var', 'let', 'const', 'assignment'], ['guide/02-expressions#bindings-are-immutable', 'reference/syntax#let-mutation']],
  [['mutable', 'mut', 'let mut', 'mutation', 'ref', 'reassign'], ['guide/02-expressions#mutable-state-goes-in-a-ref', 'reference/syntax#refs']],
  [['closure', 'lambda', 'arrow function', 'anonymous function'], ['guide/03-functions#lambdas', 'reference/syntax#lambdas']],
  [['def', 'fn', 'function', 'define function'], ['guide/03-functions#defining-a-function', 'reference/syntax#function-definitions']],
  [['pipe', 'method chaining', 'compose'], ['guide/03-functions#pipes-composition-and-sections']],
  [['generic', 'template', 'type parameter', 'type annotation'], ['guide/02-expressions#types-you-write-and-types-you-dont', 'reference/syntax#type-annotations-signatures']],
  [['f string', 'template literal', 'template string', 'string interpolation', 'string formatting', 'format string', 'sprintf', 'printf'],
    ['reference/syntax#string-interpolation', 'guide/06-working-with-data#strings']],
  [['multiline string', 'triple quoted string', 'heredoc', 'raw string'], ['reference/syntax#literals']],
  [['dict', 'dictionary', 'hashmap', 'hash table', 'object literal'], ['guide/06-working-with-data#map-and-set', 'stdlib/map', 'stdlib/hash_map']],
  [['await', 'async await', 'promise', 'future', 'thread', 'goroutine', 'concurrency', 'parallel'], ['advanced/concurrency-1-tasks', 'stdlib/async']],
  [['effect', 'side effect', 'effect row', 'effect system'], ['guide/07-effects-and-io', 'guide/07-effects-and-io#the-effect-row', 'advanced/effects-1-rows', 'advanced/effects-7-reference']],
  [['FileRead', 'FileWrite', 'Stdout', 'Stderr', 'Stdin', 'Net', 'Exec', 'capability', 'permission', 'sandbox'],
    ['guide/07-effects-and-io#labels-name-capabilities', 'advanced/effects-4-authority', 'advanced/effects-3-labels']],
  [['import', 'require', 'include', 'use'], ['guide/09-modules-and-projects#importing', 'reference/syntax#modules-import-export']],
  [['package', 'dependency', 'npm', 'pip', 'cargo', 'medaka.toml', 'package manager'], ['guide/09-modules-and-projects#medakatoml-and-project-layout', 'advanced/projects-with-dependencies']],
  [['unit test', 'testing', 'assert', 'pytest', 'jest'], ['guide/10-tooling-and-workflow#test', 'advanced/testing']],
  [['formatter', 'prettier', 'rustfmt'], ['guide/10-tooling-and-workflow#fmt']],
  [['ffi', 'c function', 'call c', 'extern'], ['advanced/foreign-functions', 'reference/syntax#externs-primitive-declarations-see-stdlibruntimemdk']],
  [['cast', 'type conversion', 'convert string int', 'parse int', 'string to int'], ['int.parse', 'runtime.intToString']],
  [['int to string', 'number to string'], ['core.display', 'runtime.intToString']],
  [['command line argument', 'argv', 'sys.argv'], ['runtime.args', 'stdlib/args', 'guide/11-writing-scripts#flags-and-help']],
  [['keyword', 'reserved word'], ['reference/syntax#reserved-words-keywords']],
  [['random number', 'shuffle', 'dice'], ['stdlib/random', 'runtime.setSeed']],
  [['current time', 'timestamp', 'now'], ['time.now', 'stdlib/time']],
  [['append to list', 'push', 'concatenate', 'concat'], ['core.append', OPERATORS]],
  [['python'], [['guide/from-python', 'guide/11-writing-scripts#python-and-shell-idioms-in-medaka']]],
  [['haskell', 'ocaml'], ['guide/haskell-ocaml-delta']],
];
