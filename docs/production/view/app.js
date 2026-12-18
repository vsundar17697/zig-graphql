'use strict';
const page = document.body.dataset.page;
const base = page === 'overview' ? 'docs/production/view/' : '';
const doc = base + '../';
const home = base ? 'view.html' : '../../../view.html';
const { phases, journal, reference, stamp } = project;
const tasks = phases.flatMap(p => p.tasks);
const current = phases.find(p => p.status === 'Current');
const openIssues = tasks.filter(t => t.state === 'P0');
const done = p => p.tasks.filter(t => t.state === 'Verified').length;
const params = new URLSearchParams(location.search);
const route = id => base + 'phase.html?g=' + id.split('.')[0] + (id.includes('.') ? '#' + id : '');
const pages = {overview:'Overview',phases:'Phases',work:'Work',standards:'Standard',foundation:'Foundation',api:'APIs',tenancy:'Tenancy',learnings:'Learnings',reference:'Reference'};
const url = key => key === 'overview' ? home : base + key + '.html';
const active = ['phase','horizon'].includes(page) ? 'phases' : page;
const el = s => document.querySelector(s);
const esc = x => String(x).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;');
const date = s => new Date(s+'T00:00:00Z').toLocaleDateString('en-GB',{day:'numeric',month:'short',year:'numeric',timeZone:'UTC'});
const paths = {
  search:'M19 19l-4-4 M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0',
  right:'M4 12h16m-6-6 6 6-6 6',arrow:'M7 17 17 7M7 7h10v10',
  chevron:'m9 6 6 6-6 6',code:'m8 6-6 6 6 6m8-12 6 6-6 6M14 3l-4 18',
  db:'M4 6a8 3 0 1 0 16 0 8 3 0 1 0-16 0m0 0v12a8 3 0 1 0 16 0V6M4 12a8 3 0 1 0 16 0',
  box:'M3 7l9-5 9 5v10l-9 5-9-5zM3 7l9 5 9-5m-9 5v10',
  close:'M6 6l12 12M6 18 18 6'
};
function icon(name,size=16){
  return `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.75" aria-hidden="true"><path d="${paths[name]}"/></svg>`;
}
function badge(state){
  return `<span class="tag ${state.toLowerCase()}">${esc(state)}</span>`;
}
function jump(href,label){
  return `<a class="jump" href="${href}">${esc(label)} ${icon('right')}</a>`;
}
function heading(label,title,desc,meta=''){
  return `<div class="heading"><div class="eyebrow">${label}</div><h1>${esc(title)}</h1><p>${esc(desc)}</p>${meta}</div>`;
}
function panelTitle(title,to,label,count='',hot=false){
  return `<div class="title"><div class="line"><h2>${esc(title)}</h2>${count!==''?`<span class="count ${hot?'hot':''}">${count}</span>`:''}</div>${jump(to,label)}</div>`;
}
function progress(p){
  return `<div class="progress" aria-hidden="true">${p.tasks.map(t=>`<span class="${t.state==='Verified'?'ok':t.state==='Partial'?'part':''}"></span>`).join('')}</div>`;
}
function notes(entries){
  return entries.map(n=>`<article class="note" data-kind="${esc(n.kind)}"><div class="code">${esc(n.kind)}<span class="date">${date(n.date)}</span></div>
  <div><h3>${esc(n.finding)}</h3><p>${esc(n.lesson)}</p></div>
  <div class="source"><a href="${route(n.id)}">${n.id}</a><a href="${doc+esc(n.link)}">Source ↗</a></div></article>`).join('');
}
function overview(){
  const p = current || phases.find(p=>p.status!=='Closed') || phases.at(-1);
  const queue = p.tasks.filter(t=>['Partial','Next','Active'].includes(t.state));
  const summary = [['Phases',phases.length],['Feature checks',tasks.length],['Verified',tasks.filter(t=>t.state==='Verified').length],['Journal entries',journal.length]];
  return `<section class="hero">
    <div><div class="eyebrow"><b>Engineering</b> / ${date(stamp)}</div>
    <h1>Project overview</h1>
    <p>A Zig foundation for transactional CRUD over REST and GraphQL. First-class workflows are on the horizon.</p>
    <div class="labels"><span class="tag current">Pre-production</span>
    <span class="meta">${icon('code')} Zig ${project.zig}</span><span class="meta">${icon('box')} Hasura ${project.hasura}</span><span class="meta">${icon('db')} Postgres ${project.pg}</span></div></div>
    <img class="drawing" src="${base}stack.svg" alt="Application code above the pg-gql engine and PostgreSQL">
  </section>
  <section class="box layers">
    <div class="title"><h2>Architecture <span class="code">Planned</span></h2>${jump(url('foundation'),'App ownership')}</div>
    <div class="tiers">${project.contract.layers.map(([title,body,dest],i)=>`<a href="${dest.startsWith('G')?route(dest):url(dest)}">
      <div class="line"><span class="code">0${i+1}</span>${icon('arrow',15)}</div><h3>${esc(title)}</h3><p>${esc(body)}</p></a>`).join('')}</div>
    <div class="scope"><p><strong>Setup</strong> Lock isolation permanently. Migrate per database, per schema or once for shared rows. ${jump(url('tenancy'),'Migration rules')}</p>
    <p><strong>Standard</strong> Convert clients and metadata once. No legacy routes or compatibility flags. ${jump(url('standards'),'Project rules')}</p>
    <p><strong>Horizon</strong> App-owned workflows with built-in state machine tests and coverage. ${jump(url('horizon'),'Explore workflows')}</p>
    <p><strong>Outside core</strong> Streaming, subscriptions, analytics, OLAP, scheduling, identity issuance and hosting.</p></div>
  </section>
  <section class="box panel">${panelTitle('Delivery phases',url('phases'),'All phases',phases.length)}
    <div class="timeline">${phases.map(x=>`<a class="stop" data-state="${x.status}" href="${route(x.id)}"><span class="code">${x.id}</span><strong>${esc(x.title)}</strong><small>${x.status}</small></a>`).join('')}</div>
  </section>
  <div class="cols">
    <section class="box panel">${panelTitle(p.id+' · '+p.title,route(p.id),'Phase details')}
    <p>${esc(p.goal)}</p>
    <div class="line current-meta"><span class="muted">${done(p)} of ${p.tasks.length} verified</span>${badge(p.status)}</div>
    ${progress(p)}${queue.map(t=>`<a class="item" href="${route(t.id)}"><span class="code">${t.id}</span><b>${esc(t.name)}</b>${badge(t.state)}</a>`).join('')||`<p>${esc(p.exit)}</p>`}
    </section>
    <section class="box panel">${panelTitle('Production blockers',url('work')+'?state=P0','Acceptance tests',openIssues.length,true)}
    ${openIssues.map(t=>`<a class="item" href="${route(t.id)}"><span class="alert">!</span><b>${esc(t.name)}</b><span class="code end">${t.id}</span>${icon('chevron')}</a>`).join('')||'<p>No open blockers.</p>'}
    </section>
  </div>
  <section class="section">${panelTitle('Latest learnings',url('learnings'),'Full journal')}
    <div class="box">${notes(journal.slice(0,3))}</div>
  </section>
  <div class="box summary">${summary.map(([k,v])=>`<div class="stat"><div class="code">${k}</div><strong>${v}</strong></div>`).join('')}</div>`;
}
function roadmap(){
  return heading('Delivery / '+phases.length+' phases','Phase plan','Open a phase for acceptance tests, edge cases and exit criteria.')+
    `<div class="cards">${phases.map(p=>`<a class="box card" href="${route(p.id)}">
    <div class="line"><span class="code">${p.id} / ${esc(p.owner)}</span>${badge(p.status)}</div>
    <h2>${esc(p.title)}</h2><p>${esc(p.goal)}</p>
    <div class="line"><span class="muted">${done(p)} / ${p.tasks.length} verified · ${p.depends==='None'?'Start here':'Requires '+p.depends}</span>${icon('right',19)}</div>
    </a>`).join('')}</div><div class="gate"><span class="code">Exit rule</span><p>Verify every row. Close dependencies. Record evidence and rehearse rollback.</p></div>
    <section class="box panel">${panelTitle('Horizon · Workflows',url('horizon'),'Explore workflows')}<p>Future scope, separate from release gates. Model business transitions and test every allowed and rejected action.</p></section>`;
}
function table(headers,widths,rows){
  return `<div class="box"><table><thead><tr>${headers.map((h,i)=>`<th style="width:${widths[i]}%">${h}</th>`).join('')}</tr></thead><tbody>${rows.map(([attrs,...cells])=>`<tr ${attrs}>${cells.map((c,i)=>`<td data-label="${headers[i]}">${c}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`;
}
function taskTable(list,linked){
  return table(['Feature','Status','Acceptance','Edge cases'],[24,14,34,28],list.map(t=>[
    `id="${t.id}" data-state="${t.state}" data-phase="${t.id.split('.')[0]}" ${linked?'data-link':''}`,
    `<a href="${route(t.id)}"><span class="code">${t.id}</span><strong>${esc(t.name)}${linked?' ↗':''}</strong></a>`,
    badge(t.state),esc(t.test),esc(t.edge)
  ]));
}
function phase(){
  const p = phases.find(p=>p.id===params.get('g')) || current || phases[0];
  document.title = p.id+' · '+p.title+' · pg-gql';
  const i = phases.indexOf(p);
  const meta = `<div class="labels">${badge(p.status)}<span class="meta">${done(p)} / ${p.tasks.length} verified</span><span class="meta">${esc(p.owner)}</span>${p.depends==='None'?'':`<span class="meta">Requires ${p.depends}</span>`}</div>`;
  return heading(`<a href="${url('phases')}">Phases</a> / ${p.id}`,p.title,p.goal,meta)+taskTable(p.tasks,false)+
    `<aside class="gate"><span class="code">Exit criteria</span><p>${esc(p.exit)}</p></aside>
    <div class="pages">${i?`<a href="${route(phases[i-1].id)}">← ${phases[i-1].title}</a>`:'<span></span>'}
    ${i<phases.length-1?jump(route(phases[i+1].id),phases[i+1].title):jump(url('reference'),'Reference')}</div>`;
}
function filters(placeholder,fields){
  return `<div class="filters"><input type="search" id="filter" aria-label="${placeholder}" placeholder="${placeholder}">${fields.map(([key,label,options])=>
  `<select aria-label="${label}" data-key="${key}"><option value="">${label}</option>${options.map(o=>`<option>${esc(o)}</option>`).join('')}</select>`).join('')}<button class="btn" id="clear">Reset</button><span class="muted" aria-live="polite" id="matches"></span></div>`;
}
function work(){
  const states = ['Active','Partial','Next','P0','Planned','Verified'];
  const list = [...tasks].sort((a,b)=>states.indexOf(a.state)-states.indexOf(b.state));
  return heading('Delivery / '+date(stamp),'Work tracker','Partial means some evidence exists. Next is queued. P0 blocks production.')+
    filters('Find work or edge cases',[['state','All statuses',states.filter(s=>tasks.some(t=>t.state===s))],['phase','All phases',phases.map(p=>p.id)]])+taskTable(list,true);
}
function learnings(){
  return heading('Project journal','Learnings','Evidence, decisions and engineering principles. Each links to its source and phase.')+
    filters('Find a learning',[['kind','All types',[...new Set(journal.map(n=>n.kind))]]])+`<div class="box">${notes(journal)}</div>`;
}
function inventory(){
  const groups = i=>[...new Set(reference.map(r=>r[i]))].sort();
  return heading('Hasura '+project.hasura+' / '+reference.length+' candidates','Reference inventory','Discovery only. Entries marked excluded are kept for migration checks. Streaming, OLAP and scheduling stay outside the roadmap.')+
    filters('Find a command or setting',[['surface','All surfaces',groups(0)],['area','All areas',groups(2)]])+
    table(['Candidate','Surface','Area','Evidence source'],[46,16,20,18],reference.map(([surface,name,area,origin])=>[
      `data-surface="${esc(surface)}" data-area="${esc(area)}"`,`<code>${esc(name)}</code>`,esc(surface),esc(area),esc(origin)]))+
    '<div class="pages" id="paginate"></div>';
}
const articles = [['foundation','App foundation'],['architecture','Architecture'],['review','Review'],['parity','Coverage'],['delivery','Release gates'],['phases','Checklist'],['journal','Journal'],['standards','Project standard'],['api','API contracts'],['tenancy','Tenant routing'],['horizon','Workflow horizon']];
const views = {overview,phases:roadmap,phase,work,learnings,reference:inventory,foundation,api:guide,tenancy:guide,standards:guide,horizon:guide};
document.body.innerHTML = `<header><div class="wrap">
  <a href="${home}" class="brand"><img src="${base}mark.svg" alt="" width="30" height="30">pg-gql</a>
  <nav aria-label="Project">${Object.entries(pages).map(([k,v])=>`<a href="${url(k)}" ${active===k?'aria-current="page"':''}>${v}</a>`).join('')}</nav>
  <button type="button" class="search" id="open">${icon('search',18)} Search<kbd>⌘ K</kbd></button></div></header>
  <main class="wrap">${views[page]()}<p class="empty" hidden>No matches. Change filters or reset.</p></main>
  <footer><div class="wrap"><span>Snapshot · ${date(stamp)}</span><div class="right">
  ${articles.slice(0,6).map(([file,name])=>`<a href="${doc+file}.md">${name} ↗</a>`).join('')}
  <a href="${url('horizon')}">Horizon</a><a href="${doc}tracking.md">Update guide ↗</a></div></div></footer>
  <dialog aria-label="Search project"><div class="line"><input type="search" autocomplete="off" id="query" aria-label="Search project" placeholder="Search features, decisions, commands…" autofocus>
  <button class="btn" aria-label="Close search" id="close">${icon('close',19)}</button></div><div id="results"></div></dialog>`;

if (el('#filter')){
  const input = el('#filter'), selects = Array.from(document.querySelectorAll('select'));
  const rows = Array.from(document.querySelectorAll('tbody tr, .note'));
  const pager = el('#paginate');
  const perPage = pager ? 40 : Infinity;
  let number = 0;
  input.value = params.get('q') || '';
  for(const select of selects) select.value = params.get(select.dataset.key) || '';
  function filter(){
    const q = input.value.toLowerCase().trim();
    const matches = rows.filter(r=>selects.every(s=>!s.value||r.dataset[s.dataset.key]===s.value)&&r.textContent.toLowerCase().includes(q));
    const start = pager ? number*perPage : 0;
    const shown = new Set(matches.slice(start,start+perPage));
    rows.forEach(r=>r.hidden=!shown.has(r));
    el('#matches').textContent = matches.length+' of '+rows.length;
    el('.empty').hidden = matches.length>0;
    if(pager){
      pager.hidden = matches.length<=perPage;
      pager.innerHTML = `<button class="btn" ${number===0?'disabled':''}>← Previous</button><span class="muted">${start+1}–${start+shown.size} of ${matches.length}</span><button class="btn" ${start+perPage>=matches.length?'disabled':''}>Next →</button>`;
      pager.querySelectorAll('button').forEach((btn,i)=>btn.onclick=()=>{number+=i?1:-1;filter();el('.filters').scrollIntoView({block:'start'});});
    }
  }
  const resetPage = ()=>{number=0;filter();};
  input.oninput = resetPage;
  selects.forEach(s=>s.onchange=resetPage);
  el('#clear').onclick=()=>{input.value='';selects.forEach(s=>s.selectedIndex=0);resetPage();};
  document.querySelectorAll('tr[data-link]').forEach(row=>row.onclick=e=>{
    if(!e.target.closest('a')&&!window.getSelection().toString()) location.href=row.querySelector('a').href;
  });
  filter();
}
const dialog = el('dialog');
const index = [
  ['Horizon','Workflows and state machine coverage',url('horizon')],
  ...Object.entries(pages).map(([key,title])=>['Page',title,url(key)]),
  ...phases.map(p=>[p.id,p.title,route(p.id),p.goal]),
  ...tasks.map(t=>[t.id,t.name,route(t.id),t.test+' '+t.edge]),
  ...Object.entries(project.guides).flatMap(([key,g])=>g.blocks.map(b=>
    [pages[key] || g.title,b.title,url(key)+'#'+slug(b.title),b.entries.flat().join(' ')])),
  ...journal.map(n=>[n.kind,n.finding,url('learnings')+'?q='+encodeURIComponent(n.finding),n.lesson]),
  ...articles.map(([file,name])=>['Document',name,doc+file+'.md']),
  ...reference.map(([surface,name])=>[surface,name,url('reference')+'?q='+encodeURIComponent(name)])
];
function search(){
  const q=el('#query').value.trim().toLowerCase();
  const hits=index.filter(([group,title,href,extra])=>[group,title,extra].join(' ').toLowerCase().includes(q));
  el('#results').innerHTML=hits.slice(0,50).map(([group,title,href])=>`<a href="${esc(href)}"><span class="code">${esc(group)}</span>${esc(title)}</a>`).join('')||'<p class="empty">No matches</p>';
}
el('#open').onclick=()=>{el('#query').value='';search();dialog.showModal();el('#query').focus();};
el('#close').onclick=()=>dialog.close();
dialog.onclick=e=>{if(e.target===dialog||e.target.closest('a'))dialog.close();};
el('#query').oninput=search;
el('#query').onkeydown=e=>{
  if(e.key==='Enter')el('#results a')?.click();
  if(e.key==='ArrowDown'){e.preventDefault();el('#results a')?.focus();}
};
document.addEventListener('keydown',e=>{
  if((e.metaKey||e.ctrlKey)&&e.key.toLowerCase()==='k'){e.preventDefault();el('#open').click();}
});
if(page==='horizon')initWorkflowExample();
if(page==='tenancy'){
  document.querySelectorAll('.sample select').forEach(input=>input.onchange=updateExample);
  updateExample();
}
if(location.hash)document.getElementById(location.hash.slice(1))?.scrollIntoView({block:'center'});

function foundation(){
  const {ownership, extensions, proof, rules} = project.contract;
  const section=(name,headers,widths,rows)=>`<section class="foundation"><h2>${name}</h2>
    ${table(headers,widths,rows.map(([key,...values])=>['',`<strong>${esc(key)}</strong>`,...values.map(esc)]))}</section>`;
  return `<section class="hero"><div><div class="eyebrow"><b>Design</b> / Proposed</div>
    <h1>App foundation</h1>
    <p>Your app owns the executable. Pin the Zig engine, bring in editable features and ship one binary.</p>
    <div class="labels">${jump(route('G1.09'),'Composition gate')} ${jump(url('api'),'API contracts')} ${jump(url('tenancy'),'Tenant routing')}</div></div>
    <img class="drawing" src="stack.svg" alt="App code, pg-gql and Postgres"></section>`+
    section('Who owns what',['Source','Owner','Contract'],[32,22,46],ownership)+
    section('Extension points',['Extension','App supplies','Engine guarantees'],[21,34,45],extensions)+
    `<details class="box panel foundation"><summary>${rules.length} composition rules</summary><ol>${rules.map(r=>`<li>${esc(r)}</li>`).join('')}</ol></details>`+
    section('Proof feature · Reserve the last seat',['Step','Acceptance'],[32,68],proof)+
    `<div class="gate"><span class="code">Boundary test</span><p>G1 stays open if a native command needs a core patch, duplicated policy or a second service. Native modules are trusted code. Isolate untrusted extensions.</p></div>`;
}

function slug(s){
  return s.toLowerCase().replaceAll(/[^a-z0-9]+/g,'-');
}
function prose(text){
  return esc(text).replace(/\*\*([^*]+)\*\*/g,'<strong>$1</strong>')
    .replace(/\[([^\]]+)\]\((https:\/\/[^)]+)\)/g,'<a href="$2">$1</a>');
}
function workflowExample(){
  return `<section class="box sample workflow">
    <div class="title"><h2>Try a seat reservation</h2><span class="code">Illustration · No data saved</span></div>
    <div class="flow-controls"><label>Command<select id="command"><option>Hold</option><option>Confirm</option><option>Release</option></select></label>
    <label>Guard<select id="guard"><option>Pass</option><option>Fail</option></select></label>
    <button type="button" class="btn" id="step">Apply command</button>
    <button type="button" class="btn" id="reset-flow">Start over</button></div>
    <div class="example-result" aria-live="polite"></div></section>`;
}
function initWorkflowExample(){
  // One illustrative branch per row in the horizon example. No engine calls.
  const rows=project.guides.horizon.blocks.find(b=>b.title==='Example · seat reservation').entries.slice(0,3);
  const initial=rows[0][0];
  let state=initial;
  const render=(action, effect)=>{
    el('.example-result').innerHTML=[['State',state],['Last command',action],['Outcome',effect]]
      .map(([label,value])=>`<div><span class="code">${label}</span><code>${esc(value)}</code></div>`).join('');
  };
  function reset(){
    state=initial;
    el('#command').selectedIndex=el('#guard').selectedIndex=0;
    render('None','Try Hold, then Confirm or Release.');
  }
  el('#step').onclick=()=>{
    const command=el('#command').value;
    const row=rows.find(([from,rule])=>from===state && rule.startsWith(command+' '));
    if(!row)return render(command,'Invalid transition. No change.');
    if(el('#guard').value==='Fail')return render(command,'Guard failed. No change.');
    const [next,...effects]=row[2].split('. ');
    state=next;
    render(command,effects.join('. '));
  };
  el('#reset-flow').onclick=reset;
  reset();
}
function guide(){
  const {title,description,blocks}=project.guides[page];
  return `<div class="heading"><div class="eyebrow">${page==='horizon'?'<b>Horizon</b> / Unscheduled':'<b>Design</b> / Proposed'}</div><h1>${title}</h1>
    <p>${prose(description)}</p></div>`+
    (page==='tenancy'?example():page==='horizon'?workflowExample():'')+
    `<div class="guide-layout"><aside><span class="code">In this guide</span>
    ${blocks.map(b=>`<a href="#${slug(b.title)}">${esc(b.title)}</a>`).join('')}
    ${page==='horizon'?jump(url('phases'),'Current roadmap'):jump(route({api:'G3.16',tenancy:'G2.11',standards:'G2.12'}[page]),'Acceptance tests')}
    ${Object.keys(project.guides).filter(k=>k!==page).map(k=>jump(url(k),project.guides[k].title)).join('')}</aside>
    <div>${blocks.map(({title,headers,entries,notes})=>`<section class="foundation" id="${slug(title)}">
      <h2>${esc(title)}</h2>
      ${table(headers, [22,41,37],entries.map(([k,...cells])=>['',`<strong>${esc(k)}</strong>`,...cells.map(esc)]))}
      ${notes.map(t=>`<p>${prose(t)}</p>`).join('')}
    </section>`).join('')}</div></div>`;
}
function example(){
  const fields=[['project','Example project',['A · Database per tenant','B · Schema per tenant','C · Shared rows']],
    ['tenant','Verified tenant',['North','South']],['op','Operation',['Query','Mutation','REST']]];
  return `<section class="box sample"><div class="title"><h2>Follow a request</h2><span class="code">Simulation · 3 separate projects</span></div>
    <div class="choices">${fields.map(([id,k,options])=>`<label>${k}<select id="sample-${id}">${options.map(o=>`<option>${o}</option>`).join('')}</select></label>`).join('')}</div>
    <div class="example-result" aria-live="polite"></div></section>`;
}
function updateExample(){
  const choice=id=>el('#sample-'+id).selectedIndex;
  const projectIndex=choice('project'), tenant=['north','south'][choice('tenant')], op=choice('op');
  const rows=project.guides.tenancy.blocks.find(b=>b.title==='Same API, different storage').entries;
  const location=[`db_${tenant[0]}.public.orders`,`shared.${tenant}.orders`,`shared.public.orders · tenant_id = ${tenant}`][projectIndex];
  const migration=['2 databases','2 schemas','1 shared database'][projectIndex];
  el('.example-result').innerHTML=[['Client request', rows[op][1]],['Bound target',location],['DDL for 2 tenants',migration]]
    .map(([label,value])=>`<div><span class="code">${label}</span><code>${esc(value)}</code></div>`).join('');
}
