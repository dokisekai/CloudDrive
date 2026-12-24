/*
 * Native Finder operator playbook, designed for the trusted CUA JavaScript
 * session. It is NOT a standalone shell/Node UI controller. The host first
 * verifies the manifest's exact domain ID using the Python verifier, selects
 * Finder through cua.getApp("com.apple.finder"), and then calls prepare and
 * commit in separate CUA calls. Every group/phase is externally verified
 * against remote ciphertext; a failed action is never automatically replayed.
 */
function createFinderNativeWorkflow(app, config) {
  const groups = [
    ["01-single-file", ["single.bin"]],
    ["02-single-folder", ["folder"]],
    ["03-multiple-files", ["a.bin", "b.bin", "zero.bin"]],
    ["04-multiple-folders", ["alpha", "beta", "gamma"]],
    ["05-mixed", ["file.bin", "folder", "other.bin"]],
    ["06-nested-mixed", ["a.bin", "b.bin", "treeA", "treeB"]],
  ];
  const must = (valid, reason) => { if (!valid) throw new Error(reason); };
  must(/^CloudDrive-CD-Live-(WebDAV|S3|FTP|FTPS|SMB|NFS)(-MBP)?$/.test(config.mount), "Explicit fixture only");
  must(/^CD-operation-matrix-[A-Za-z0-9-]{1,65}$/.test(config.run), "Unique fixture run only");
  must(/^[0-9a-fA-F-]{36}$/.test(config.verifiedDomain), "Verifier-confirmed domain required");
  must(/^\/Users\/[^/]+\/Library\/CloudStorage$/.test(config.cloudStorage), "Unexpected mount root");
  must(config.localSource.startsWith("/") && !config.localSource.includes("/Library/CloudStorage/"), "Dedicated local source required");
  const root = config.cloudStorage + "/" + config.mount + "/" + config.run;
  const prefix = "Renamed-";
  const observe = () => app.getAXState({ disableDiffing: true, emit: false });
  const names = s => [...s.matchAll(/^\s*\d+ 图像(?: \(selected\))? ([^,\n]+)(?:, Description: [^\n]+)?, Secondary Actions: 打开$/gm)].map(m=>m[1]).sort();
  const selected = s => (s.match(/图像 \(selected\)/g)||[]).length;
  const equal = (a,b) => JSON.stringify([...a].sort())===JSON.stringify([...b].sort());
  const tabList = s => [...s.matchAll(/^\s*(\d+) 标签页 .*Value: (on|off)$/gm)].map(m=>({index:+m[1],active:m[2]==="on"}));
  const empty = s => /Value: 0个项目/.test(s) && names(s).length===0;
  const title = (s,t) => s.includes('Window: "'+t+'"');
  let pending = null;

  async function navigate(path) {
    let s=await observe();
    if(!s.includes("PathTextField")) { await app.pressKey("super+shift+g"); s=await observe(); }
    for(let i=0;i<4;i++) {
      const field=s.split("\n").find(line=>line.includes("文本栏 (settable)")&&line.includes("PathTextField"));
      must(field,"Go To Folder field absent, stop");
      if(field.includes("Value: "+path)&&field.trim().endsWith(path)) {
        await app.pressKey("Return"); return await observe();
      }
      await app.setValue(+field.match(/^\s*(\d+) /)[1],path);
      s=await observe();
    }
    throw Error("Exact destination path not confirmed");
  }
  async function otherTab(s) {
    const tabs=tabList(s);
    must(tabs.length===2&&tabs.filter(t=>t.active).length===1,"Use a dedicated two-tab test window");
    await app.click(tabs.find(t=>!t.active).index);
    return await observe();
  }
  async function selectExact(s, expected, folder) {
    must(title(s,folder)&&equal(names(s),expected),"Unexpected source / item set; stop");
    await app.pressKey("super+a");
    const a=await observe();
    must(equal(names(a),expected)&&selected(a)===expected.length,"Selection mismatch");
    return a;
  }
  async function start() {
    // Never reuse a user's existing window or tab set.
    await app.pressKey("super+n"); return await observe();
  }
  async function prepare(phase, i, verifiedPredecessor) {
    must(!pending,"A prepared action is still pending");
    must(verifiedPredecessor===true,"External predecessor phase verification required");
    must(["added","copied","renamed","moved","deleted"].includes(phase),"Unsupported native phase");
    must(Number.isInteger(i)&&groups[i],"Invalid scenario");
    const [group,raw]=groups[i];
    const expected=phase==="moved"?raw.map(n=>prefix+n):raw;
    let s, singleRename=false, renameSheet=false;
    if(phase==="added") {
      const dst=await navigate(root+"/"+group+"/MatrixSource");
      must(title(dst,"MatrixSource")&&empty(dst),"Local import target isn't empty");
      if(tabList(dst).length===0) {await app.pressKey("super+t");let current=await observe();must(tabList(current).length===2,"Cannot create exactly two tabs");}
      else await otherTab(dst);
      s=await selectExact(await navigate(config.localSource+"/"+group+"/MatrixSource"),expected,"MatrixSource");
    } else {
      const folder=phase==="deleted"?"MatrixCopy":"MatrixSource";
      s=await selectExact(await navigate(root+"/"+group+"/"+folder),expected,folder);
      if(phase==="renamed") {
        if(raw.length===1) {
          await app.pressKey("Return"); await app.pressKey("super+Left"); await app.typeText(prefix);
          singleRename=true;
          // Inline editor has no AX text field: host must inspect screenshot
          // before committing. Separate prepare/commit calls are mandatory.
          await app.getScreenshot();
        } else {
          const first=s.match(/^\s*(\d+) 图像 \(selected\)/m);
          must(first,"No selected item");
          await app.click(+first[1],{mouseButton:"right"});
          const menu=await observe();
          const item=menu.match(new RegExp("^\\s*(\\d+) 重新命名…, Description: 给"+raw.length+"个项目重新命名…, ID: cmdRename:","m"));
          must(item,"Unexpected batch rename menu count");
          await app.click(+item[1]);
          s=await observe();
          must(s.includes("Value: 添加文本")&&s.includes("Value: "+prefix)&&s.includes("Value: 名称之前"),"Preset batch Rename to Add Text / Renamed- / Before Name");
          renameSheet=true;
        }
      }
    }
    pending={phase,i,expected,s,singleRename,renameSheet};
    return {phase,group,selected:expected,requiresVisualRenameCheck:singleRename,observedState:s};
  }
  async function commit(observationConfirmed) {
    must(pending&&observationConfirmed===true,"Verify prepared selection in preceding call; no blind commit");
    const {phase,i,expected,singleRename,renameSheet}=pending;
    const s=await observe();
    pending=null; // uncertain operations require an independent read, not retry
    if(phase==="renamed") {
      if(singleRename) {
        must(equal(names(s),expected)&&selected(s)===1,"Inline rename source changed");
        await app.pressKey("Return");
      } else {
        must(renameSheet&&s.includes("Value: 添加文本")&&s.includes("Value: "+prefix)&&s.includes("Value: 名称之前"),"Rename configuration changed");
        const button=s.match(/^\s*(\d+) 按钮 重新命名$/m); must(button,"Rename confirmation missing");
        await app.click(+button[1]);
      }
    } else {
      must(equal(names(s),expected)&&selected(s)===expected.length,"Prepared selection changed");
      if(phase==="deleted") {
        must(title(s,"MatrixCopy"),"Only independent copy may be deleted");
        await app.pressKey("super+BackSpace");
      } else {
        await app.pressKey("super+c");
        const fresh=await observe(); must(equal(names(fresh),expected)&&selected(fresh)===expected.length,"Clipboard source selection changed");
        let target;
        if(phase==="added") target=await otherTab(fresh);
        else {
          await app.pressKey("super+Up");
          const parent=await observe();
          const dest=phase==="moved"?"MatrixMoved":"MatrixCopy";
          const match=parent.match(new RegExp("^\\s*(\\d+) 图像(?: \\(selected\\))? "+dest+", Secondary Actions: 打开$","m"));
          must(match,"Exact sibling destination missing");
          await app.click(+match[1],{clickCount:2});
          target=await observe(); must(title(target,dest),"Incorrect destination");
        }
        // Never use paste(path), Go To Folder or other text clipboard actions
        // between Cmd+C and Cmd+V. Wait for both source selection and empty
        // target AX tree. These checks eliminated the late clipboard race.
        must(empty(target),"Destination not confirmed empty");
        await app.pressKey(phase==="moved"?"super+alt+v":"super+v");
      }
    }
    const result=await observe();
    must(!result.includes("永久删除")&&!result.includes('Window: "Unknown"'),"Unexpected dialog: stop and inspect");
    return {phase,group:groups[i][0],attempted:true,observedState:result,pass:false,
      note:"Only remote evidence verification can declare PASS."};
  }
  return {start,prepare,commit};
}
if(typeof module!=="undefined"&&module.exports)module.exports={createFinderNativeWorkflow};
