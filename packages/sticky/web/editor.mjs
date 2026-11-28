import MarkdownIt from 'markdown-it';
import {Schema, Slice} from 'prosemirror-model';
import {EditorState, TextSelection} from 'prosemirror-state';
import {EditorView} from 'prosemirror-view';
import {baseKeymap, toggleMark, setBlockType, wrapIn, lift} from 'prosemirror-commands';
import {history, undo, redo, closeHistory} from 'prosemirror-history';
import {keymap} from 'prosemirror-keymap';
import {wrapInList, splitListItem, sinkListItem, liftListItem} from 'prosemirror-schema-list';
import {InputRule, inputRules, wrappingInputRule, textblockTypeInputRule} from 'prosemirror-inputrules';
import {schema as basic, MarkdownParser, MarkdownSerializer, defaultMarkdownParser, defaultMarkdownSerializer} from 'prosemirror-markdown';

const nodes = basic.spec.nodes.update('list_item', {
  ...basic.spec.nodes.get('list_item'), attrs: {checked: {default: null}},
  toDOM: node => ['li', {'data-checked': node.attrs.checked}, 0],
  parseDOM: [{tag: 'li', getAttrs: dom => ({checked: dom.hasAttribute('data-checked') ? dom.getAttribute('data-checked') === 'true' : null})}]
}).append({
  table: {group:'block', content:'table_row+', toDOM:()=>['table',['tbody',0]], parseDOM:[{tag:'table'}]},
  table_row: {content:'table_cell+', toDOM:()=>['tr',0], parseDOM:[{tag:'tr'}]},
  table_cell: {content:'inline*', attrs:{header:{default:false}, align:{default:null}}, toDOM:n=>[n.attrs.header?'th':'td', {style:n.attrs.align ? 'text-align:'+n.attrs.align : null},0], parseDOM:[{tag:'th',attrs:{header:true}},{tag:'td'}]},
  source_block: {group:'block', atom:true, attrs:{source:{}}, toDOM:n=>['pre',{'class':'source-block'},n.attrs.source]},
  footnote: {inline:true, group:'inline', atom:true, attrs:{label:{}}, toDOM:n=>['sup',n.attrs.label]}
});
export const schema = new Schema({nodes, marks:basic.spec.marks.addToEnd('strike', {toDOM:()=>['s',0],parseDOM:[{tag:'s'},{tag:'del'}]})});
const tokenizer = MarkdownIt('default', {html:false, breaks:false, linkify:false, typographer:false});
tokenizer.validateLink = value => !/[\u0000-\u001f]/.test(value) && (!/^[a-z][a-z0-9+.-]*:/i.test(value) || /^(https?:|mailto:|file:|t3:|slack:|obsidian:)/i.test(value));
// Preserve metadata/footnote definitions verbatim instead of turning them into editable prose.
tokenizer.block.ruler.before('hr', 'source_block', (state, start, end, silent) => {
  const line = state.src.slice(state.bMarks[start],state.eMarks[start]);
  let stop = start + 1;
  if (start === 0 && line === '---') {
    while(stop < end && !/^(---|\.\.\.)\s*$/.test(state.src.slice(state.bMarks[stop],state.eMarks[stop]))) stop++;
    if(stop === end) return false;
    stop++;
  } else if (/^\[\^[^\]]+\]:/.test(line)) {
    while(stop < end && /^(?: {4}|\t)/.test(state.src.slice(state.bMarks[stop],state.eMarks[stop]))) stop++;
  } else return false;
  if(silent) return true;
  const token=state.push('source_block','',0); token.map=[start,stop]; token.content=state.src.slice(state.bMarks[start],state.eMarks[stop-1]);
  state.line=stop; return true;
});
tokenizer.inline.ruler.before('link','footnote',(state,silent)=>{
  const match=/^\[\^([^\]\n]+)\]/.exec(state.src.slice(state.pos));
  if(!match) return false;
  if(!silent){const token=state.push('footnote','',0);token.content=match[1];}
  state.pos+=match[0].length;return true;
});
tokenizer.core.ruler.before('inline','reference_sources',state=>{
  const lines=state.src.split('\n'), result=[];
  let end=0;
  for(const token of state.tokens){
    if(token.level===0&&token.map&&token.nesting!==-1){
      const gap=lines.slice(end,token.map[0]).join('\n').trim();
      if(gap){const raw=new state.Token('source_block','',0);raw.map=[end,token.map[0]];raw.content=gap;result.push(raw);}
      end=token.map[1];
    }
    result.push(token);
  }
  const gap=lines.slice(end).join('\n').trim();
  if(gap){const raw=new state.Token('source_block','',0);raw.map=[end,lines.length];raw.content=gap;result.push(raw);}
  state.tokens=result;
});
tokenizer.core.ruler.after('inline','tasks', state=>{
  for(let i=0;i<state.tokens.length;i++) {
    const token=state.tokens[i], inline=state.tokens[i+2];
    if(token.type!=='list_item_open'||state.tokens[i+1]?.type!=='paragraph_open'||inline?.type!=='inline')continue;
    const first=inline.children?.[0], match=first?.type==='text' && /^\[([ xX])\]\s+/.exec(first.content);
    if(match){token.attrSet('checked',match[1]!==' ');first.content=first.content.slice(match[0].length);}
  }
});
export const parser = new MarkdownParser(schema,tokenizer,{
  ...defaultMarkdownParser.tokens,
  list_item:{block:'list_item',getAttrs:t=>({checked:t.attrGet('checked')??null})},
  s:{mark:'strike'}, table:{block:'table'}, thead:{ignore:true}, tbody:{ignore:true}, tr:{block:'table_row'},
  th:{block:'table_cell',getAttrs:t=>({header:true,align:t.attrGet('style')?.replace('text-align:','')??null})},
  td:{block:'table_cell',getAttrs:t=>({header:false,align:t.attrGet('style')?.replace('text-align:','')??null})},
  source_block:{node:'source_block',getAttrs:t=>({source:t.content})},
  footnote:{node:'footnote',getAttrs:t=>({label:t.content})}
});
export const serializer = new MarkdownSerializer({
  ...defaultMarkdownSerializer.nodes,
  list_item(state,node){if(node.attrs.checked!==null)state.write(node.attrs.checked?'[x] ':'[ ] ');state.renderContent(node);},
  source_block(state,node){state.write(node.attrs.source);state.closeBlock(node);},
  footnote(state,node){state.write('[^'+node.attrs.label+']');},
  table(state,node){
    node.forEach((row,_,index)=>{
      state.write('| ');
      row.forEach((cell,__,column)=>{
        if(column)state.write(' | ');
        const value=serializer.serialize(schema.nodes.doc.create(null,schema.nodes.paragraph.create(null,cell.content)));
        state.write(value.replace(/(?<!\\)\|/g,'\\|'));
      });
      state.write(' |\n');
      if(index===0){state.write('| '+Array.from({length:row.childCount},(_,i)=>{const align=row.child(i).attrs.align;return align==='center'?':---:':align==='right'?'---:':align==='left'?':---':'---';}).join(' | ')+' |\n');}
    });state.closeBlock(node);
  }
},{...defaultMarkdownSerializer.marks,strike:{open:'~~',close:'~~',mixable:true,expelEnclosingWhitespace:true}});

// Keep untouched top-level blocks byte-for-byte, including reference definitions and spacing.
export function sourceDocument(source) {
  const doc=parser.parse(source), tokens=tokenizer.parse(source,{}), starts=[];
  for(const token of tokens)if(token.level===0&&token.map&&token.nesting!==-1)starts.push(token.map[0]);
  const offsets=[0];for(let i=0;i<source.length;i++)if(source[i]==='\n')offsets.push(i+1);
  const originals=new WeakMap();
  if(starts.length===doc.childCount)doc.forEach((node,_,index)=>originals.set(node,source.slice(index===0?0:offsets[starts[index]],index+1<starts.length?offsets[starts[index+1]]:source.length)));
  return {doc, content(current){
    if(current.eq(doc))return source;
    const blocks=[];current.forEach(node=>blocks.push(originals.get(node)??serializer.serialize(schema.nodes.doc.create(null,node))+'\n\n'));
    return blocks.map((block,index)=>index<blocks.length-1&&!block.endsWith('\n\n')?block+'\n'.repeat(block.endsWith('\n')?1:2):block).join('');
  }};
}
function itemAt(state){for(let d=state.selection.$from.depth;d>0;d--)if(state.selection.$from.node(d).type===schema.nodes.list_item)return {node:state.selection.$from.node(d),pos:state.selection.$from.before(d)};return null;}
function selectedItems(state){
  const items=[];
  if(state.selection.empty){const item=itemAt(state);if(item)items.push(item);}
  else state.doc.nodesBetween(state.selection.from,state.selection.to,(node,pos)=>{if(node.type===schema.nodes.list_item)items.push({node,pos});});
  return items;
}
function task(state,dispatch){
  const items=selectedItems(state);if(!items.length)return false;
  const checked=!items.every(item=>item.node.attrs.checked===true),tr=state.tr;
  for(const item of items)tr.setNodeMarkup(item.pos,null,{checked});dispatch?.(tr);return true;
}
function checklist(state,dispatch){
  const items=selectedItems(state);
  if(items.length){const checked=items.every(item=>item.node.attrs.checked!==null)?null:false,tr=state.tr;for(const item of items)tr.setNodeMarkup(item.pos,null,{checked});dispatch?.(tr);return true;}
  return wrapInList(schema.nodes.bullet_list)(state,tr=>{for(const item of selectedItems(state.apply(tr)))tr.setNodeMarkup(item.pos,null,{checked:false});dispatch?.(tr);});
}
const list = type => (state,dispatch)=>{
  if(itemAt(state)){
    const $from=state.selection.$from;
    for(let d=$from.depth;d>0;d--){const node=$from.node(d);if(node.type===schema.nodes.bullet_list||node.type===schema.nodes.ordered_list){
      if(node.type===type)return liftListItem(schema.nodes.list_item)(state,dispatch);
      dispatch?.(state.tr.setNodeMarkup($from.before(d),type));return true;
    }}
  }
  return wrapInList(type)(state,dispatch);
};
export const commands={
  bold:toggleMark(schema.marks.strong),italic:toggleMark(schema.marks.em),strike:toggleMark(schema.marks.strike),code:toggleMark(schema.marks.code),
  heading:(s,d)=>setBlockType(s.selection.$from.parent.type===schema.nodes.heading?schema.nodes.paragraph:schema.nodes.heading,{level:2})(s,d),
  bullets:list(schema.nodes.bullet_list),numbers:list(schema.nodes.ordered_list),quote:(s,d)=>{
    for(let depth=s.selection.$from.depth;depth>0;depth--)if(s.selection.$from.node(depth).type===schema.nodes.blockquote)return lift(s,d);
    return wrapIn(schema.nodes.blockquote)(s,d);
  },
  checklist,checkItem:task,undo,redo
};
export function createEditor(parent,source,onChange,onFinish) {
  let original=sourceDocument(source), popup=null;
  const keys={
    'Mod-b':commands.bold,'Mod-i':commands.italic,'Mod-Shift-x':commands.strike,'Mod-e':commands.code,'Mod-Shift-c':commands.code,
    'Mod-k':()=>{editLink();return true;},'Mod-Shift-h':commands.heading,'Mod-Shift-7':commands.numbers,'Mod-Shift-8':commands.bullets,
    'Mod-Shift-l':checklist,'Mod-Enter':task,'Mod-Shift-u':task,'Mod-Shift-9':commands.quote,
    'Mod-z':undo,'Mod-Shift-z':redo,'Mod-y':redo,
    'Enter':(s,d)=>splitListItem(schema.nodes.list_item,{checked:itemAt(s)?.node.attrs.checked===null?null:false})(s,d),
    'Tab':sinkListItem(schema.nodes.list_item),'Shift-Tab':liftListItem(schema.nodes.list_item),
    'Escape':()=>{if(popup)closeLink();else onFinish(content());return true;}
  };
  for(let level=1;level<=6;level++)keys['Mod-'+level]=setBlockType(schema.nodes.heading,{level});
  const plugins=[history(),keymap(keys),keymap(baseKeymap),inputRules({rules:[
    new InputRule(/^\[([ xX])\] $/,(state,match,start,end)=>{const item=itemAt(state);return item?state.tr.delete(start,end).setNodeMarkup(item.pos,null,{checked:match[1]!==' '}):null;}),
    wrappingInputRule(/^\s*>\s$/,schema.nodes.blockquote),wrappingInputRule(/^\s*([-+*])\s$/,schema.nodes.bullet_list),
    wrappingInputRule(/^(\d+)\.\s$/,schema.nodes.ordered_list,m=>({order:+m[1]})),
    textblockTypeInputRule(/^(#{1,6})\s$/,schema.nodes.heading,m=>({level:m[1].length})),
    textblockTypeInputRule(/^```([\w-]+)?\s$/,schema.nodes.code_block,m=>({params:m[1]||''}))
  ]})];
  const view=new EditorView(parent,{
    state:EditorState.create({schema,doc:original.doc,plugins}), attributes:{'aria-label':'Note editor',spellcheck:'true'},
    clipboardTextParser(text,context,plain){return plain||context.parent.type.spec.code?null:Slice.maxOpen(parser.parse(text));},
    dispatchTransaction(tr){view.updateState(view.state.apply(tr));if(tr.docChanged)onChange(content());},
    nodeViews:{list_item(node,view,getPos){
      const dom=document.createElement('li'),contentDOM=document.createElement('div'),box=document.createElement('button');
      box.type='button';box.className='task-box';box.contentEditable='false';box.setAttribute('role','checkbox');box.tabIndex=-1;
      dom.append(box,contentDOM);
      function update(value){if(value.type!==schema.nodes.list_item)return false;node=value;dom.classList.toggle('task',node.attrs.checked!==null);box.hidden=node.attrs.checked===null;box.setAttribute('aria-checked',String(node.attrs.checked===true));box.setAttribute('aria-label',node.attrs.checked?'Uncheck task':'Check task');return true;}
      box.onmousedown=e=>e.preventDefault();box.onclick=()=>{view.dispatch(closeHistory(view.state.tr).setNodeMarkup(getPos(),null,{checked:!node.attrs.checked}));view.focus();};
      update(node);return {dom,contentDOM,update,stopEvent:e=>e.target===box,ignoreMutation:m=>m.type==='attributes'&&(m.target===box||m.target===dom)};
    }},
    handleClick(_view,_pos,event){const link=event.target.closest('a');if(link&&(event.metaKey||event.ctrlKey)){window.webkit?.messageHandlers.editor.postMessage({type:'open',url:link.getAttribute('href')});return true;}return false;}
  });
  function content(){return original.content(view.state.doc);}
  function closeLink(){popup?.remove();popup=null;view.focus();}
  function editLink(){
    if(popup){popup.querySelector('input').focus();return;}
    let {from,to,$from}=view.state.selection,mark=null;
    const child=$from.parent.childAfter($from.parentOffset);
    mark=child.node?.marks.find(m=>m.type===schema.marks.link)||$from.marks().find(m=>m.type===schema.marks.link);
    if(mark){
      const runs=[];let run=null;
      $from.parent.forEach((node,offset)=>{const start=$from.start()+offset;if(node.marks.some(m=>m.eq(mark))){if(!run){run={from:start,to:start};runs.push(run);}run.to=start+node.nodeSize;}else run=null;});
      const found=runs.find(run=>run.from<=from&&run.to>=to);if(found){from=found.from;to=found.to;}
    }
    const label=view.state.doc.textBetween(from,to,' ');
    popup=document.createElement('form');popup.className='link-editor';popup.setAttribute('aria-label','Edit link');
    const labelInput=document.createElement('input'),urlInput=document.createElement('input');
    labelInput.value=label;labelInput.placeholder='Link text';labelInput.setAttribute('aria-label','Link text');
    urlInput.value=mark?.attrs.href||'';urlInput.placeholder='Paste a URL';urlInput.setAttribute('aria-label','Link URL');urlInput.required=true;
    // Custom app links (obsidian:, t3:, slack:) are valid destinations too.
    urlInput.type='text';
    const apply=document.createElement('button');apply.textContent='Done';apply.type='submit';
    const remove=document.createElement('button');remove.textContent='Remove link';remove.type='button';remove.hidden=!mark;
    const cancel=document.createElement('button');cancel.textContent='Cancel';cancel.type='button';cancel.onclick=closeLink;
    popup.append(labelInput,urlInput,remove,cancel,apply);document.body.append(popup);
    popup.onkeydown=e=>{if(e.key==='Escape'){e.preventDefault();e.stopPropagation();closeLink();}};
    popup.onsubmit=e=>{e.preventDefault();const href=urlInput.value.trim();if(!href)return;
      if(!/^(https?:|mailto:|file:|t3:|slack:|obsidian:|\/|#)/i.test(href)){urlInput.setCustomValidity('Use a web URL or app link.');urlInput.reportValidity();return;}
      let fallback='Link';try{fallback=new URL(href).hostname.replace(/^www\./,'')||fallback;}catch{}
      let tr=closeHistory(view.state.tr),text=labelInput.value.trim()||fallback;
      const nextMark=schema.marks.link.create({href});
      tr=text===label?tr.addMark(from,to,nextMark):tr.replaceWith(from,to,schema.text(text,[nextMark]));view.dispatch(tr.setSelection(TextSelection.create(tr.doc,from+text.length)));closeLink();};
    urlInput.oninput=()=>urlInput.setCustomValidity('');
    remove.onclick=()=>{view.dispatch(closeHistory(view.state.tr).removeMark(from,to,schema.marks.link));closeLink();};
    urlInput.focus();urlInput.select();
  }
  return {view,content,focus:()=>view.focus(),command(name){
      if(popup){if(name==='undo'||name==='redo')document.execCommand(name);return;}
      if(name==='link'){editLink();return;}const action=commands[name];if(action){view.dispatch(closeHistory(view.state.tr));action(view.state,view.dispatch,view);view.focus();}
    },
    replace(source){popup?.remove();popup=null;original=sourceDocument(source);view.updateState(EditorState.create({schema,doc:original.doc,plugins}));},
    finish(){if(popup){closeLink();return;}onFinish(content());},destroy(){popup?.remove();view.destroy();}};
}
if(typeof window!=='undefined'&&document.getElementById('editor')) {
  const send=value=>window.webkit?.messageHandlers.editor.postMessage(value);
  window.stickyEditor=createEditor(document.getElementById('editor'),'',markdown=>send({type:'change',markdown}),markdown=>send({type:'finish',markdown}));
  send({type:'ready'});
}
