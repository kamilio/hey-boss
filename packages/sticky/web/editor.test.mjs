import test from 'node:test';
import assert from 'node:assert/strict';
import {performance} from 'node:perf_hooks';
import {EditorState, TextSelection} from 'prosemirror-state';
import {history, closeHistory} from 'prosemirror-history';
import {schema,parser,serializer,sourceDocument,commands} from './editor.mjs';
function stateFor(source){return EditorState.create({schema,doc:parser.parse(source),plugins:[history()]});}
function selectText(state,text){let from;state.doc.descendants((node,pos)=>{if(from===undefined&&node.isText&&node.text.includes(text))from=pos+node.text.indexOf(text);});assert.notEqual(from,undefined);return state.apply(state.tr.setSelection(TextSelection.create(state.doc,from,from+text.length)));}
function run(state,name){let next=state.apply(closeHistory(state.tr));assert(commands[name](next,tr=>{next=next.apply(tr);}),name+' handled');return next;}
test('formatting and history operate on rendered text',()=>{
  let state=selectText(stateFor('Hello 🚀'),'🚀');
  for(const [command,mark] of [['bold','strong'],['italic','em'],['strike','strike'],['code','code']]){
    state=selectText(state,'🚀');
    const before=state.doc;state=run(state,command);assert(state.doc.rangeHasMark(state.selection.from,state.selection.to,schema.marks[mark]));
    state=run(state,'undo');assert(state.doc.eq(before));state=run(state,'redo');assert(!state.doc.eq(before));state=run(state,'undo');
  }
});
test('multiple checklist items toggle together and undo',()=>{
  let state=stateFor('- [ ] First\n- [x] Second\n');state=state.apply(state.tr.setSelection(TextSelection.create(state.doc,3,state.doc.content.size-3)));
  state=run(state,'checkItem');assert(state.doc.firstChild.content.content.every(n=>n.attrs.checked));
  state=run(state,'checkItem');assert(state.doc.firstChild.content.content.every(n=>!n.attrs.checked));
  state=run(state,'checklist');assert(state.doc.firstChild.content.content.every(n=>n.attrs.checked===null));
  state=run(state,'undo');assert(state.doc.firstChild.content.content.every(n=>n.attrs.checked===false));
});
test('untouched Markdown is exact, including metadata, footnotes and link references',()=>{
  const source='---\nkind: private\n---\n\n# Heading\n\n[First][ref] and [second][ref].[^1]\n\n[ref]: https://example.com/a%20b?q=(x)\n\n[^1]: Keep this footnote.\n';
  const original=sourceDocument(source);assert.equal(original.content(original.doc),source);
  let state=selectText(EditorState.create({schema,doc:original.doc}), 'First');state=state.apply(state.tr.insertText('Changed'));
  const saved=original.content(state.doc);assert(saved.includes('[ref]: https://example.com/a%20b?q=(x)'));assert(saved.includes('[^1]: Keep this footnote.'));assert(saved.includes('kind: private'));
  assert(parser.parse(saved).eq(state.doc));
});
test('tables, nested lists, code, images, app links and strikes round-trip',()=>{
  const source='# Title\n\n- [x] Outer\n  - [ ] Nested\n\n| Key | Value |\n|:---|---:|\n| a\\|b | **yes** |\n\n```mermaid\ngraph TD; A-->B\n```\n\n![Picture](https://example.com/a.png)\n\n[Open](obsidian://open?path=a%20b) and ~~done~~.\n';
  const doc=parser.parse(source);assert(parser.parse(serializer.serialize(doc)).eq(doc));
});
test('changing lists preserves content',()=>{
  let state=selectText(stateFor('- First\n- Second'),'First');state=run(state,'numbers');assert.equal(state.doc.firstChild.type.name,'ordered_list');assert.equal(state.doc.textContent,'FirstSecond');
});
test('creating a checklist covers all selected paragraphs and quotes toggle',()=>{
  let state=stateFor('First\n\nSecond');state=state.apply(state.tr.setSelection(TextSelection.create(state.doc,1,state.doc.content.size-1)));
  state=run(state,'checklist');assert.equal(state.doc.firstChild.childCount,2);assert(state.doc.firstChild.content.content.every(n=>n.attrs.checked===false));
  state=selectText(stateFor('Quoted'),'Quoted');state=run(state,'quote');assert.equal(state.doc.firstChild.type.name,'blockquote');state=run(state,'quote');assert.equal(state.doc.firstChild.type.name,'paragraph');
});
test('large-note edits reuse unchanged blocks',()=>{
  const source='# Large\n\n'+Array.from({length:3000},(_,i)=>`Paragraph ${i}: [Label](https://example.com/${i}) with **bold** text.\n\n`).join('');
  const original=sourceDocument(source);let state=selectText(EditorState.create({schema,doc:original.doc}),'Paragraph 1500');
  const start=performance.now();for(let i=0;i<20;i++){state=state.apply(state.tr.insertText('x'));original.content(state.doc);}
  const elapsed=performance.now()-start;console.log(`3000 paragraphs, 20 edits + Markdown snapshots: ${elapsed.toFixed(1)} ms`);assert(elapsed<1000);
});
