const english = document.documentElement.lang === 'en';
const prefix = english ? '/en/' : '/';
const get = selector => document.querySelector(selector);
const all = selector => [...document.querySelectorAll(selector)];
const menu = get('#menu');
const mobile = matchMedia('(max-width:860px)');
function openMenu(open) {
  get('#links').classList.toggle('open', open);
  menu.setAttribute('aria-expanded', String(open));
}
function layout() {
  menu.hidden = !mobile.matches;
  openMenu(false);
}
layout();
document.documentElement.classList.add('js');
mobile.addEventListener('change', layout);
document.addEventListener('click', e => {
  openMenu(e.target === menu && menu.getAttribute('aria-expanded') !== 'true');
});
document.addEventListener('keydown', e => {
  if (e.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    openMenu(false);
    menu.focus();
  }
});
const links = all('.guide nav a');
function scrollState() {
  get('.top').hidden = scrollY < innerHeight * .75;
  if (!links.length) return;
  const chosen = links.filter(a => get(a.hash).getBoundingClientRect().top < 130).pop();
  links.forEach(a => a === chosen ? a.setAttribute('aria-current','location') : a.removeAttribute('aria-current'));
}
addEventListener('scroll', scrollState, {passive:true});
addEventListener('pageshow',scrollState);

const choices = all('.choices a');
function navigate() {
  const hash = location.hash.slice(1);
  const old = {protocols:'features/#protocols',vault:'features/#vault',sync:'features/#sync',coverage:'security/#coverage','coverage-title':'security/#coverage',start:'docs/#start',faq:'docs/#faq',compare:'compare/'};
  if (get('.overview') && Object.hasOwn(old,hash)) {
    location.replace(prefix+old[hash]);
    return;
  }
  if (choices.length) {
    const chosen = choices.find(a=>a.hash===location.hash) || choices[0];
    choices.forEach(a => {
      get(a.hash).hidden = a!==chosen;
      if(a===chosen) a.setAttribute('aria-current','true');
      else a.removeAttribute('aria-current');
    });
    if (chosen.hash===location.hash) get('.protocol').scrollIntoView();
  }
}
navigate();
addEventListener('hashchange',navigate);
choices.forEach(a=>a.onclick=e=>{
  e.preventDefault();
  history.replaceState(null,'',a.hash);
  choices.forEach(item=>{
    get(item.hash).hidden = item!==a;
    if(item===a) item.setAttribute('aria-current','true');
    else item.removeAttribute('aria-current');
  });
});
if (get('#list')) {
  const files = english ? [['Iceland.jpg',12],['Design draft.pdf',28],['Coastline.mov',360],['Notes.txt',1]] : [['冰岛旅行.jpg',12],['建筑手稿.pdf',28],['海岸线.mov',360],['灵感笔记.txt',1]];
  const local = new Set([1]);
  const total = files.reduce((sum, [,size]) => sum + size, 0);
  const usage = get('#usage');
  const buttons = files.map(([name,size],index) => {
    const row = document.createElement('div');
    row.className = 'row';
    row.innerHTML = '<span><i></i>' + name + '</span><span>' + size + ' MB</span><button></button>';
    const button = row.querySelector('button');
    button.onclick = () => {
      const removed = local.delete(index);
      if (!removed) local.add(index);
      update(english ? (removed ? 'Freed ' + size + ' MB. The cloud file remains.' : 'Downloaded ' + name) : (removed ? '已腾出 ' + size + ' MB，云端文件仍在' : '已下载 ' + name));
    };
    get('#list').append(row);
    return button;
  });
  function update(message) {
    const used = [...local].reduce((sum,index) => sum + files[index][1], 0);
    buttons.forEach((button,index) => {
      button.textContent = local.has(index) ? (english ? 'Remove download' : '移除下载') : (english ? 'Download' : '下载');
      button.setAttribute('aria-label',button.textContent + ' ' + files[index][0]);
    });
    usage.style.setProperty('--used', (100 * used / total) + '%');
    usage.textContent = english ? 'On disk: ' + used + ' MB · Samples: ' + total + ' MB' : '本地占用 ' + used + ' MB · 示例文件共 ' + total + ' MB';
    get('#feedback').textContent = message;
  }
  update(english ? 'Downloaded Design draft.pdf' : '已下载建筑手稿.pdf');
  get('#reset').hidden = false;
  get('#reset').onclick = () => {
    local.clear();
    local.add(1);
    update(english ? 'Reset. Only the design draft is downloaded.' : '已重置，只有手稿保留下载');
  };
}
if (get('.switch')) {
  get('.switch').hidden=false;
  all('.switch button').forEach((b,i)=>b.onclick=()=>{
    all('.switch button').forEach(item=>item.setAttribute('aria-pressed',String(item===b)));
    get('.art code').textContent=i?'Y6w3Ftq8…kPM=.c9r':(english?'Design draft.pdf':'建筑手稿.pdf');
  });
}
if(get('.advisor')){
const advisor = document.querySelector('.advisor');
const options = [...advisor.querySelectorAll('button')];
const products = [...document.querySelectorAll('.products article')];
const advice = english ? [
  'Start with CloudDrive for on-demand access on Mac to your own storage and compatible Cryptomator vaults. Test a small directory first.',
  'Consider Mountain Duck for mounting remote storage on both Mac and Windows.',
  'Consider CloudMounter if you already have several cloud accounts and prefer direct connections.',
  'Consider Cryptomator if your current sync client works well and you want to add an encrypted vault.',
  'Consider Cyberduck for occasional transfers between local and remote folders.',
  'Consider rclone for reusable scripts and bulk transfers.',
  'Try Finder’s built-in Connect to Server for simple local-network shares.',
  'All seven options are shown below. Select a product for official information.'
] : [
  '优先看 CloudDrive。只想在 Mac 上按需使用自己的存储，还希望直接读写 Cryptomator 保险库，可以从一个测试目录开始。',
  '优先看 Mountain Duck。两台电脑都需要挂载远程存储时，可以在访达和 Windows 文件资源管理器中使用相近的操作方式。',
  '优先看 CloudMounter。已有 Google Drive 和 Dropbox 账号时，直接接入账号可以省去另行配置 WebDAV 网关的步骤。',
  '优先看 Cryptomator。如果现有同步客户端已经满足需求，可以保留原来的同步方式，只给私密文件增加一个加密库。',
  "可先看 Cyberduck。偶尔传输文件时，可以直接选择远端目录和本地文件。",
  "可先看 rclone。适合把重复的批量传输写进脚本。",
  "可先用 Mac 访达的「连接服务器」。只需访问内网共享时，可以从系统自带的功能开始。",
  "下方展示全部七种方案。点击产品名查看官方资料。"
];
function recommend(index) {
  options.forEach((button, i) => button.setAttribute('aria-pressed', String(i === index)));
  products.forEach((row, i) => row.classList.toggle('recommended', i === index));
  advisor.querySelector('p').textContent = advice[index];
}
options.forEach((button, i) => button.addEventListener('click', () => { recommend(i); history.replaceState({scenario:i},''); }));
const saved = Number(history.state?.scenario);
recommend(options[saved] ? saved : 7);
advisor.hidden = false;
}
if(get('#copy')){
  const from = new URLSearchParams(location.search).get('from');
  if(['start','open-vault','new-vault'].includes(from)){
    get('#resume').href=prefix+'docs/#'+from;
    get('#resume').textContent=english?'Continue the guide →':'继续刚才的教程 →';
  }
  const copy=get('#copy');
  copy.hidden=false;
  copy.onclick=async()=>{
    const address=location.origin+prefix+'download/';
    try{await navigator.clipboard.writeText(address);copy.textContent=english?'Download link copied':'已复制下载页地址'}
    catch{const field=get('input');field.value=address;field.hidden=false;field.select();copy.textContent=english?'Copy the link below':'请复制下方地址'}
  };
}

// Keep the current section when switching languages.
all('a.language').forEach(a => a.addEventListener('click', () => { if(location.hash) a.hash = location.hash; if(location.search) a.search = location.search; }));
