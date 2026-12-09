'use strict';
// The browser speaks only to the same-origin loopback worker. Windows SSPI
// negotiation with BC280 and the LLM API key stay in the Python process.
const el = id => document.getElementById(id);
const all = (selector, root = document) => [...root.querySelectorAll(selector)];
const nodes = { tasks: null, overview: null, running: false, linesVersion: 0, focusedTask: '' };
const active = new Set(['Queued', 'Processing', 'InterventionRequired', 'PendingReview']);
const stages = {Requisition:'Branch requisition', Sourcing3Quote:'Three-quote sourcing', GoodsReceiving:'Goods receiving', Invoice3WayMatch:'Invoice three-way match'};
const statuses = {InterventionRequired:'Intervention required', PendingReview:'Pending review'};
const formatQty = new Intl.NumberFormat('en-KE', {maximumFractionDigits:5});
const formatKes = new Intl.NumberFormat('en-KE', {style:'currency',currency:'KES',maximumFractionDigits:2});
// Create text nodes for every user, supplier and BC value. PDF text, override
// replies, vendor names and OData errors can contain arbitrary punctuation.
function node(tag, text, className) {
  const out = document.createElement(tag);
  if (text !== undefined && text !== null) out.textContent = String(text);
  if (className) out.className = className;
  return out;
}
function glyph(name) {
  const uri = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(uri, 'svg'), use = document.createElementNS(uri, 'use');
  svg.setAttribute('class','glyph'); svg.setAttribute('aria-hidden','true');
  use.setAttribute('href','#i-' + name); svg.append(use); return svg;
}
// Preserve structured FastAPI validation feedback and BC conflict messages so
// the reviewer can correct a submission or refresh a stale version.
async function api(path, options={}) {
  const response = await fetch(path,{cache:'no-store',...options});
  const raw = await response.text();
  let data;
  try { data = raw ? JSON.parse(raw) : {}; } catch { data = {}; }
  if (!response.ok) {
    const error = data.detail || data.error || raw || response.statusText;
    throw new Error(Array.isArray(error) ? error.map(e => e.msg || String(e)).join(' · ') :
      (typeof error === 'object' ? error.message || JSON.stringify(error) : error));
  }
  return data;
}
function postJson(path, value) {
  return api(path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(value)});
}
function feedback(container, message='', failed=false) {
  container.textContent = message; container.className = 'feedback ' + (failed ? 'bad' : 'good');
}
// All tables use column definitions shared by their header and body; this
// preserves ERP identifiers, leading zeros and numeric alignment on mobile.
function table(columns, rows) {
  const grid=node('table'), head=grid.createTHead().insertRow(), body=grid.createTBody();
  for (const [title,,numeric] of columns) {
    const th=node('th',title,numeric?'num':''); th.scope='col'; head.append(th);
  }
  for (const row of rows) {
    const tr=body.insertRow();
    for (const [,read,numeric] of columns) {
      const td=tr.insertCell(), value=read(row);
      if (numeric) td.className='num';
      if (value instanceof Node) td.append(value); else td.textContent=value ?? '—';
    }
  }
  return grid;
}
function empty(title, description, icon='review') {
  const wrap=node('div',null,'empty'), emblem=node('span',null,'empty-icon');
  emblem.append(glyph(icon)); wrap.append(emblem,node('h3',title),node('p',description)); return wrap;
}

const pages = {
  '/': 'home', '/requisition': 'requisition', '/quotes': 'quotes', '/receiving': 'receiving',
  '/invoice': 'invoice', '/reviews': 'reviews', '/records': 'records', '/logs': 'logs'
};
const page = pages[location.pathname.replace(/\/$/, '') || '/'] || 'home';
const query = new URLSearchParams(location.search);
el('page').append(el('page-' + page).content.cloneNode(true));
document.title = document.querySelector('main h1').textContent + ' · Umoja SACCO';
for (const item of all('#navigation a')) {
  if (pages[item.getAttribute('href')] === page) item.setAttribute('aria-current', 'page');
}
const navToggle = document.querySelector('.nav-toggle');
navToggle.addEventListener('click', () => {
  const open = el('navigation').classList.toggle('open');
  navToggle.setAttribute('aria-expanded', String(open));
});

function link(url, text, className) {
  const result = node('a', text, className);
  result.href = url;
  return result;
}

const localTime = new Intl.DateTimeFormat('en-KE', {
  dateStyle: 'medium', timeStyle: 'medium', timeZone: 'Africa/Nairobi'
});
const docNumber = task => task.createdBcDocumentNo || task.createdBCDocumentNo || '';
const reviewUrl = number => '/reviews?task=' + encodeURIComponent(number);

// Pass the actual BC reference along each handoff. Goods receiving records a GRN,
// but the invoice submission still needs the original purchase order.
function handoff(task) {
  const next = {
    Requisition: ['/quotes', docNumber(task), 'Compare quotes for '],
    Sourcing3Quote: ['/receiving', docNumber(task), 'Receive against '],
    GoodsReceiving: ['/invoice', task.referenceNo, 'Match an invoice for ']
  }[task.stage];
  if (!next?.[1]) return null;
  const [path, reference, label] = next;
  return {url: path + '?reference=' + encodeURIComponent(reference), label: label + reference};
}

function renderHome() {
  const kpis = nodes.overview?.kpis || {};
  const tiles = [
    ['Pending review', kpis.pendingReview, '/reviews'],
    ['Interventions', kpis.interventions, '/reviews'],
    ['Purchase orders', kpis.purchaseOrders, '/records#orders-section'],
    ['Staged invoices', kpis.purchaseInvoices, '/records#invoices-section']
  ];
  el('metrics').replaceChildren(...tiles.map(([label, count, url]) => {
    const tile = link(url, '', 'metric');
    tile.append(node('span', label), node('b', count ?? '—'));
    return tile;
  }));
  if (!nodes.tasks) return;
  const latest = nodes.tasks;
  const actionable = latest.find(t => ['InterventionRequired', 'PendingReview'].includes(t.status));
  const ongoing = latest.find(t => ['Queued', 'Processing'].includes(t.status));
  const row = node('p');
  if (actionable) {
    const label = actionable.status === 'InterventionRequired' ? 'Review an exception' : 'Review the proposal';
    row.append(node('strong', label + ' · '), link(reviewUrl(actionable.entryNo),
      'Task ' + actionable.entryNo + ' · ' + (stages[actionable.stage] || actionable.stage)));
  } else if (ongoing) {
    row.append('Worker is evaluating ', link(reviewUrl(ongoing.entryNo), 'task ' + ongoing.entryNo), '.');
  } else {
    // Prioritize the furthest available stage, even if a newer unrelated requisition exists.
    const orderNumbers = nodes.overview && new Set(nodes.overview.purchaseOrders.map(order => order.no));
    const unfinished = (stage, previous) => latest.find(t => t.status === 'Executed' && t.stage === stage
      && (stage === 'Requisition' || !orderNumbers || orderNumbers.has(stage === 'GoodsReceiving' ? t.referenceNo : docNumber(t)))
      && !latest.some(other => other.stage === previous && other.status === 'Executed'
        && other.referenceNo === (stage === 'GoodsReceiving' ? t.referenceNo : docNumber(t))));
    const next = unfinished('GoodsReceiving', 'Invoice3WayMatch') || unfinished('Sourcing3Quote', 'GoodsReceiving') ||
      unfinished('Requisition', 'Sourcing3Quote');
    const step = next && handoff(next);
    row.append(node('strong', step ? 'Continue your workflow · ' : 'Start a request · '),
      step ? link(step.url, step.label) : link('/requisition', 'New requisition'));
  }
  el('attention').replaceChildren(row);
}

function catalogRows(catalog) {
  el('catalog').replaceChildren(catalog.length ? table([
    ['Item', r => r.no], ['Description', r => r.description],
    ['HQ inventory', r => formatQty.format(r.hqInventory ?? r.inventory), true],
    ['Last direct cost', r => formatKes.format(r.lastDirectCost), true]
  ], catalog) : empty('No items', 'BC280 returned no items.'));
}

function renderRecords() {
  for (const [id, rows, referenceLabel, reference] of [
    ['orders', nodes.overview.purchaseOrders, 'Requisition', 'yourReference'],
    ['invoices', nodes.overview.purchaseInvoices, 'Supplier invoice', 'vendorInvoiceNo']
  ]) {
    const currency = row => row.amountIncludingVat == null ? '—' : formatKes.format(row.amountIncludingVat);
    const fields = [
      ['No.', r => r.no], ['Supplier', r => r.buyFromVendorName || r.buyFromVendorNo],
      [referenceLabel, r => r[reference] || '—'], ['Total incl. VAT', currency, true], ['Status', r => r.status]
    ];
    if (id === 'orders') fields.push(['Work on order', r => {
      const links = node('div', null, 'order-links');
      links.append(link('/receiving?reference=' + encodeURIComponent(r.no), 'Receiving'),
        link('/invoice?reference=' + encodeURIComponent(r.no), 'Invoice match'));
      return links;
    }]);
    el(id).replaceChildren(rows.length ? table(fields, rows) :
      empty(id === 'orders' ? 'No purchase orders' : 'No staged invoices', 'Approved documents appear here when BC assigns a number.'));
  }
  catalogRows(nodes.overview.items);
  const vendors = nodes.overview.vendors;
  el('vendors').replaceChildren(vendors.length ? table([
    ['Supplier no.', r => r.no], ['Supplier', r => r.name], ['City', r => r.city],
    ['Status', r => ['', 'None', '_x0020_'].includes(String(r.blocked ?? '').trim()) ? 'Active' : r.blocked]
  ], vendors) : empty('No suppliers', 'BC280 returned no suppliers.'));
}

// Populate dropdowns from authoritative BC records; preserve in-progress choices on refresh.
function updateStageChoices(select, choices, placeholder, emptyMessage) {
  const previous = select.value;
  const reference = previous || (!select.dataset.loaded && query.get('reference')) || '';
  const notice = el('stage-notice');
  select.dataset.loaded = 'yes';
  select.replaceChildren(new Option(placeholder, ''), ...choices);
  select.value = choices.some(o => o.value === reference) ? reference : '';
  notice.hidden = choices.length > 0 && (!reference || Boolean(select.value));
  if (!notice.hidden) {
    notice.textContent = !choices.length ? emptyMessage : 'That reference is unavailable. Choose a current record.';
  }
  if (select.value !== previous) select.dispatchEvent(new Event('change'));
}
// BC serializes the BLOB bridge as a JSON string. Decode for review while
// keeping malformed historical values visible to the human decision maker.
function decode(value) {
  if (typeof value!=='string') return value;
  try { return JSON.parse(value); } catch { return value; }
}
function pretty(value) {
  if (value===null || value===undefined || value==='') return '—';
  if (typeof value==='object') return node('pre',JSON.stringify(value,null,2));
  return String(value);
}
function labelKey(key) {
  return key.replace(/_/g,' ').replace(/([a-z])([A-Z])/g,'$1 $2').replace(/^./,c=>c.toUpperCase());
}
function auditBody(audit) {
  const box=node('div',null,'tablebox');
  const rows=Array.isArray(audit)?audit:audit?.rows;
  if (Array.isArray(rows) && rows.length && rows.every(r=>r && typeof r==='object' && !Array.isArray(r))) {
    const keys=[...new Set(rows.flatMap(r=>Object.keys(r)))];
    box.append(table(keys.map(k=>[labelKey(k),r=>pretty(r[k])]),rows));
  } else if (Array.isArray(rows) && rows.length) box.append(node('pre',JSON.stringify(rows,null,2)));
  if (audit && typeof audit==='object' && !Array.isArray(audit)) {
    const metadata=Object.entries(audit).filter(([key])=>key!=='rows');
    if (metadata.length) box.append(table([['Check',e=>labelKey(e[0])],['Result',e=>pretty(e[1])]],metadata));
  } else if (typeof audit==='string') box.append(node('p',audit));
  return box;
}
// Each decision carries the exact @odata.etag from the displayed record.
// BC rejects stale If-Match updates if another reviewer changed the task.
function taskCard(task, draft) {
  const card=node('article',null,'panel task'); card.dataset.id=task.id; card.dataset.version=task['@odata.etag'] || '';
  const top=node('div',null,'task-top'), state=task.status;
  const style=state==='InterventionRequired'?'warn':state==='Executed'?'done':['Rejected','Failed'].includes(state)?'fail':'';
  top.append(node('h3',stages[task.stage] || task.stage),node('span',statuses[state] || state,'chip '+style)); card.append(top);
  const ref=['Task '+task.entryNo,task.branchCode,task.referenceNo,task.vendorNo].filter(Boolean);
  card.append(node('div',ref.join(' · '),'task-ref'));
  if (task.createdBcDocumentNo || task.createdBCDocumentNo) card.append(node('p','BC reference · '+(task.createdBcDocumentNo || task.createdBCDocumentNo),'good'));
  if (task.agentReasoning) card.append(node('p',task.agentReasoning,'reason'));
  if (task.errorMessage) card.append(node('p',task.errorMessage,'bad'));
  if (task.humanOverrideNote) card.append(node('p','Reviewer note · '+task.humanOverrideNote,'secondary'));
  if (task.complianceAlert) card.append(node('span','Compliance alert','chip warn'));
  if (['PendingReview','InterventionRequired','Executed'].includes(state) && task.confidenceScore!=null) {
    const score=Number(task.confidenceScore);
    card.append(node('p','Confidence · '+formatQty.format(score<=1?score*100:score)+'%','confidence'));
  }
  const audit=decode(task.comparisonAuditJson);
  if (audit && Object.keys(audit).length) {
    const detail=node('details');
    detail.append(node('summary','Comparison & audit'),auditBody(audit));
    detail.open=draft?.expanded ?? (state === 'InterventionRequired');
    card.append(detail);
  }
  // Proposed lines use the same UTF-8 BLOB / Text bridge as the comparison
  // matrix. Showing the actual staged payload lets the reviewer inspect the
  // quantities and quoted costs that AL will validate after the item number.
  const proposal=decode(task.proposedActionJson);
  if (proposal && Object.keys(proposal).length) {
    const detail=node('details'), box=node('div',null,'tablebox');
    detail.append(node('summary','Proposed BC action'));
    if(proposal.lines && Array.isArray(proposal.lines)) {
      const {lines,...header}=proposal;
      box.append(auditBody({...header,rows:lines}));
    } else box.append(auditBody(proposal));
    detail.append(box);card.append(detail);
  }
  const next = state === 'Executed' && handoff(task);
  if (next) card.append(link(next.url, next.label, 'next-action'));
  if (state==='InterventionRequired' || state==='PendingReview') {
    const form=node('form',null,'fields'); let note;
    if (state==='InterventionRequired') {
      const label=node('label','Intervention reply','field');
      note=node('textarea'); note.required=true; note.maxLength=1024; note.value=draft?.note || ''; note.placeholder='Record the correction or reason for an override.'; label.append(note); form.append(label);
    }
    const button=node('button',note?'Submit intervention reply':'Approve & commit to Business Central','primary'), result=node('p',null,'feedback');
    button.type='submit'; result.setAttribute('role','status'); form.append(button,result);
    form.addEventListener('submit',async event=>{
      event.preventDefault(); if (button.disabled) return;
      if (note && !note.value.trim()) { feedback(result,'Enter a reply before submitting.',true); return; }
      button.disabled=true; card.dataset.busy='yes';
      try {
        await postJson('/api/portal/tasks/'+encodeURIComponent(task.id)+(note?'/intervene':'/approve'),
          {etag:card.dataset.version,...(note ? {note:note.value.trim()} : {})});
        focusReview(task.entryNo);
        feedback(el('review-feedback'),note?'Reply saved. Watch this task for a new evaluation.':'Approval saved in Business Central.');
      } catch(error) { feedback(result,error.message,true); }
      finally { delete card.dataset.busy; button.disabled=false; await refresh(); }
    });
    card.append(form);
  }
  return card;
}

function renderTasks() {
  const queue = el('queue'), filter = el('queue-filter').value;
  const search = el('task-filter').value.trim().toLowerCase();
  const focus = nodes.focusedTask;
  const visible = nodes.tasks.filter(task => {
    if (focus) return String(task.entryNo) === focus || task.id === focus;
    const matchingState = filter === 'all' || active.has(task.status) === (filter === 'active');
    return matchingState && [task.entryNo, task.referenceNo, docNumber(task)]
      .some(value => String(value ?? '').toLowerCase().includes(search));
  });
  if (!visible.length) {
    queue.replaceChildren(empty('No matching tasks',
      focus || search ? 'Update the task filter or open the full queue.' : 'Submitted stages and review results appear here.'));
    return;
  }
  const prior = new Map(all('.task', queue).map(card => [card.dataset.id, card]));
  // Keep the focused form and its draft during polling. A changed BC version gets new evidence.
  const cards = visible.map(task => {
    const old = prior.get(task.id);
    if (old && (old.dataset.busy || old.dataset.version === task['@odata.etag'])) return old;
    const draft = {note: old?.querySelector('textarea')?.value, expanded: old?.querySelector('details')?.open};
    return taskCard(task, draft);
  });
  const keep = new Set(cards);
  for (const child of [...queue.children]) if (!keep.has(child)) child.remove();
  cards.forEach((card, index) => {
    if (queue.children[index] !== card) queue.insertBefore(card, queue.children[index] || null);
  });
}

const reads = {
  home: ['overview','tasks'], quotes: ['tasks'], reviews: ['tasks'],
  requisition: ['items'], receiving: ['purchase-orders'], invoice: ['purchase-orders'], records: ['overview'], logs: []
};
function renderPage() {
  if (page === 'home') renderHome();
  if (page === 'reviews' && nodes.tasks) renderTasks();
  if (page === 'records' && nodes.overview) renderRecords();
  if (page === 'requisition' && nodes.items) catalogRows(nodes.items);
  if (page === 'quotes' && nodes.tasks) {
    const complete = new Set(nodes.tasks.filter(t => t.stage === 'Sourcing3Quote' && t.status === 'Executed').map(t => t.referenceNo));
    const requisitions = nodes.tasks.filter(t => t.stage === 'Requisition' && t.status === 'Executed'
      && docNumber(t) && !complete.has(docNumber(t)));
    updateStageChoices(el('rfq'), requisitions.map(t => new Option(docNumber(t) + ' · ' + t.branchCode, docNumber(t))),
      'Select an approved requisition', 'Approve a requisition in Reviews before uploading its quotes.');
  }
  if (['receiving','invoice'].includes(page) && nodes['purchase-orders']) {
    const select = el(page === 'receiving' ? 'receiving-order' : 'invoice-order');
    const orders = nodes['purchase-orders'].map(o => new Option(o.no + ' · ' + (o.buyFromVendorName || o.buyFromVendorNo), o.no));
    updateStageChoices(select, orders, 'Select a purchase order', 'Approve a winning quote in Reviews to create a purchase order.');
  }
}

async function refresh() {
  if (nodes.running) return;
  nodes.running = true;
  const refreshButton = el('refresh');
  if (refreshButton) refreshButton.disabled = true;
  const showError = error => feedback(el('connection-feedback'), error, true);
  try {
    const responses = await Promise.allSettled([
      api('/api/health').then(status => {
        el('sync').classList.toggle('ok', Boolean(status.bcConnected));
        el('sync').lastElementChild.textContent = status.bcConnected ? 'BC280 connected' : 'BC280 offline';
        el('runtime').textContent = status.runtime || '';
        el('runtime').hidden = !status.runtime;
        return status;
      }).catch(error => {
        el('sync').classList.remove('ok');
        el('sync').lastElementChild.textContent = 'BC280 offline';
        throw error;
      }),
      ...reads[page].map(async part => {
        nodes[part] = await api('/api/portal/' + part);
        // A slower ledger query must not hold up the next step or the review queue.
        renderPage();
      })
    ]);
    const status = responses[0].value || {};
    const error = responses.find(value => value.status === 'rejected')?.reason?.message || status.error;
    showError(error || '');
    if (status.bcConnected && !error) el('last-sync').textContent = 'Synced ' + localTime.format(new Date()) + ' EAT';
  } finally {
    nodes.running = false;
    if (refreshButton) refreshButton.disabled = false;
  }
}

el('preset')?.addEventListener('click', () => {
  el('branch').value = 'NAKURU';
  el('request').value = 'Please supply 5 Epson thermal receipt printers (SACCO-PRT01) and 1 SecuGen fingerprint scanner (SACCO-BIO01) for our Nakuru branch.';
  el('request').focus();
});
for (const id of ['quotes','invoice']) {
  const input = el(id);
  if (input?.type !== 'file') continue;
  const zone = input.closest('.upload');
  zone.addEventListener('dragover', () => zone.classList.add('over'));
  for (const event of ['dragleave','drop']) zone.addEventListener(event, () => zone.classList.remove('over'));
  input.addEventListener('change', () => el(id + '-files').replaceChildren(...[...input.files].map(file => node('li', file.name))));
}
// Resolve the active PO on demand. A slower previous selection must never
// overwrite a later purchase order's editable line numbers or quantities.
el('receiving-order')?.addEventListener('change',async ()=>{
  const version=++nodes.linesVersion, order=el('receiving-order').value, region=el('receiving-lines');
  region.replaceChildren(); if(!order) return;
  region.append(node('p','Reading purchase lines…','hint'));
  try {
    const lines=await api('/api/portal/purchase-orders/'+encodeURIComponent(order)+'/lines');
    if(version!==nodes.linesVersion) return;
    const open=lines.filter(l=>Number(l.quantity)>Number(l.quantityReceived) && (!l.type || l.type==='Item'));
    region.replaceChildren(open.length?table([
      ['Item',l=>l.description || l.no],['Open',l=>formatQty.format(l.quantity-l.quantityReceived),true],
      ['Delivered',l=>{const input=node('input');input.type='number';input.min='0';input.step='any';input.required=true;input.value=String(l.quantity-l.quantityReceived);input.dataset.line=String(l.lineNo);input.setAttribute('aria-label','Delivered quantity for line '+l.lineNo+' '+l.no);return input;}]
    ],open):node('p','This order has no outstanding item lines.','hint'));
  } catch(error) {if(version===nodes.linesVersion) region.replaceChildren(node('p',error.message,'bad'));}
});

// Successful submission links directly to the committed task, where the reviewer uses its exact ETag.
function bindStage(id, send) {
  const form = el(id);
  form?.addEventListener('submit', async event => {
    event.preventDefault();
    const button = form.querySelector('[type=submit]'), out = form.querySelector('.feedback');
    if (button.disabled) return;
    button.disabled = true;
    feedback(out, 'Submitting to BC280…');
    try {
      const task = await send();
      form.reset();
      for (const files of all('.files', form)) files.replaceChildren();
      if (id === 'receive-form') {
        nodes.linesVersion++;
        el('receiving-lines').replaceChildren();
      }
      feedback(out, 'Task ' + task.entryNo + ' saved in BC280. ');
      out.append(link(reviewUrl(task.entryNo), 'Open task ' + task.entryNo + ' in Reviews'));
    } catch(error) {
      feedback(out, error.message, true);
    } finally {
      button.disabled = false;
    }
  });
}
bindStage('request-form',()=>postJson('/api/portal/stage1/requisition',{branchCode:el('branch').value,request:el('request').value.trim()}));
bindStage('quotes-form',()=>{
  const files=[...el('quotes').files];
  if(files.length!==3 || files.some(f=>!(/\.(pdf|xlsx)$/i.test(f.name)))) throw new Error('Choose exactly three PDF or XLSX quotations.');
  const body=new FormData();body.append('referenceNo',el('rfq').value.trim());files.forEach(f=>body.append('files',f));
  return api('/api/portal/stage2/upload-quotes',{method:'POST',body});
});
bindStage('receive-form',()=>{
  const lines=all('#receiving-lines input').map(input=>({lineNo:Number(input.dataset.line),quantity:Number(input.value)}));
  if(!lines.length) throw new Error('Select a purchase order with outstanding item lines.');
  return postJson('/api/portal/stage3/receive',{referenceNo:el('receiving-order').value,deliveryNote:el('delivery-note').value.trim(),lines});
});
bindStage('invoice-form',()=>{
  const file=el('invoice').files[0];if(!file || !/\.pdf$/i.test(file.name)) throw new Error('Select a supplier PDF tax invoice.');
  const body=new FormData();body.append('referenceNo',el('invoice-order').value);body.append('file',file);
  return api('/api/portal/stage4/upload-invoice',{method:'POST',body});
});

function focusReview(task) {
  nodes.focusedTask = String(task);
  const banner = el('focused-task');
  banner.hidden = false;
  banner.replaceChildren('Viewing task ' + task + '. ', link('/reviews', 'Show full review queue'));
}

if (page === 'reviews') {
  if (query.get('task')) focusReview(query.get('task'));
  const clearFocus = () => {
    nodes.focusedTask = '';
    el('focused-task').hidden = true;
    if (location.search) history.replaceState(null, '', '/reviews');
    if (nodes.tasks) renderTasks();
  };
  el('queue-filter').addEventListener('change', clearFocus);
  el('task-filter').addEventListener('input', clearFocus);
}

if (page === 'logs') {
  let follow = true, loading = false, latest = [];
  const output = el('event-log'), state = el('log-feedback');
  function showEvents() {
    const level = el('log-level').value;
    const events = latest.filter(event => !level || event.level === level);
    if (!events.length) {
      output.replaceChildren(node('p', level ? 'No events at this level.' : 'Waiting for worker activity.'));
      return;
    }
    // Keep recent activity at the top. Text nodes display messages and IDs safely.
    const lines = events.slice().reverse().map(event => {
      const entry = node('div', null, 'logline');
      const time = node('time', localTime.format(new Date(event.time)));
      time.dateTime = event.time;
      const message = node('span');
      if (event.task != null) {
        message.append(link(reviewUrl(event.task), 'Task ' + event.task), ' · ');
      }
      if (event.stage) message.append((stages[event.stage] || event.stage) + ' · ');
      message.append(event.message);
      const badge = node('span', event.level, event.level);
      entry.append(time, badge, message);
      return entry;
    });
    output.replaceChildren(...lines);
  }
  async function readEvents() {
    if (loading) return;
    loading = true;
    try {
      latest = (await api('/api/portal/logs')).events;
      feedback(state, follow ? 'Following activity · East Africa Time' : 'Live updates paused');
      showEvents();
    } catch(error) {
      feedback(state, 'Unable to read the worker log. ' + error.message, true);
    } finally {
      loading = false;
    }
  }
  el('log-level').addEventListener('change', showEvents);
  el('log-refresh').addEventListener('click', readEvents);
  el('log-follow').addEventListener('click', event => {
    follow = !follow;
    event.currentTarget.textContent = follow ? 'Pause live updates' : 'Resume live updates';
    event.currentTarget.setAttribute('aria-pressed', String(follow));
    if (follow) void readEvents();
    else feedback(state, 'Live updates paused');
  });
  void readEvents();
  setInterval(() => { if (follow && !document.hidden) void readEvents(); }, 2500);
}

el('refresh')?.addEventListener('click', refresh);
if (page === 'home') renderHome();
void refresh();
const refreshEvery = ['home','reviews'].includes(page) ? 9000 : 30000;
setInterval(() => { if (!document.hidden) void refresh(); }, refreshEvery);
