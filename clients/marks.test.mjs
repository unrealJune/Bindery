// Finding a highlight in a chapter's text (docs/CLIENT-API.md §5.2), and that both apps
// ship the same script for it. Needs nothing but Node:  node --test clients/marks.test.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const android = new URL('./android/app/src/main/assets/reader/marks.js', import.meta.url);
const apple = new URL('./apple/Bindery/Resources/marks.js', import.meta.url);
const source = readFileSync(android, 'utf8');
new Function('window', source)(globalThis);
const { match, squeeze } = globalThis.BinderyMarks;

test('both apps ship the same script', () => assert.equal(readFileSync(apple, 'utf8'), source));

test('white space and invisible characters never matter', () => {
  const text = squeeze('One lamp.\n   Two  la­mps​ and a third.');
  const [from, to] = match(text, { text: 'Two lamps\nand a' });
  assert.equal(text.slice(from, to), 'Twolampsanda');
});

test('letter case does matter', () => assert.equal(match(squeeze('the Lamp'), { text: 'lamp' }), null));

test('surroundings choose between repeats, and then the nearest', () => {
  const text = squeeze('He said no. She said no. They said no.');
  assert.equal(match(text, { text: 'said no', before: 'She ', after: '. They' })[0], text.indexOf('Shesaid') + 3);
  assert.equal(match(text, { text: 'said no', progression: 0.95 })[0], text.lastIndexOf('saidno'));
  assert.equal(match(text, { text: 'said no', progression: 0 })[0], text.indexOf('saidno'));
});

test('a passage that is gone, or was never words, is not found', () => {
  assert.equal(match('abc', { text: 'abd' }), null);
  assert.equal(match('abc', { text: ' \n ' }), null);
});
