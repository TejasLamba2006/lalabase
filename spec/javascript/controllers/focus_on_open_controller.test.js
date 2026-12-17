import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { runInNewContext } from 'node:vm'

const source = readFileSync(new URL('../../../app/javascript/controllers/focus_on_open_controller.js', import.meta.url), 'utf8')
  .replace(/^import .*\n/gm, '')
  .replace('export default class', 'class FocusOnOpenController')

// The reply field of a conversation that opens in the lane, and what holds the
// focus by the time the lane's answer is drawn.
function connected({ active, finePointer = true }) {
  const queries = []
  const window = { matchMedia: query => { queries.push(query); return { matches: finePointer } } }
  const document = { activeElement: active }
  const Controller = runInNewContext(`${source}\nFocusOnOpenController`, { Controller: class {}, window, document })
  const controller = new Controller()
  const field = { focused: 0, focus() { this.focused += 1 } }
  controller.element = field
  controller.connect()
  return { field, queries }
}

const element = (tag, { editable = false } = {}) => ({
  isContentEditable: editable,
  matches: selector => selector.split(',').map(part => part.trim()).includes(tag)
})

test('with a mouse, the field takes the focus from the body or the row that opened it', () => {
  assert.equal(connected({ active: { matches: () => false, isContentEditable: false } }).field.focused, 1)
  assert.equal(connected({ active: element('a') }).field.focused, 1)
  assert.equal(connected({ active: null }).field.focused, 1)
})

test('it asks the query of "Hover only with a mouse"', () => {
  assert.deepEqual(connected({ active: null }).queries, ['(hover: hover) and (pointer: fine)'])
})

test('on a touch screen it leaves the focus alone: no on-screen keyboard over the conversation', () => {
  assert.equal(connected({ active: null, finePointer: false }).field.focused, 0)
})

test('it never takes the focus from a field the person types in elsewhere', () => {
  for (const tag of ['input', 'textarea', 'select']) {
    assert.equal(connected({ active: element(tag) }).field.focused, 0, tag)
  }
  assert.equal(connected({ active: element('div', { editable: true }) }).field.focused, 0)
})
