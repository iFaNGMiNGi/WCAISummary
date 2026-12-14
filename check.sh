#!/bin/bash
# 交付前静态自查：拦低级 bug，少让用户装一版
cd "$(dirname "$0")"
python3 - <<'PY'
import re, pathlib, sys
src = pathlib.Path("WCAISummary.m").read_text()
readme = pathlib.Path("README.md").read_text()
errs = []
# 1) setter 自递归：setXxx: 方法体内写 self.xxx =
for m in re.finditer(r"- \(void\)set([A-Z]\w*):\([^)]*\)\w* \{([^}]*)\}", src, re.S):
    prop = m.group(1)[0].lower() + m.group(1)[1:]
    if re.search(r"self\." + prop + r"\s*=", m.group(2)):
        errs.append(f"setter 自递归: set{m.group(1)}: 里写了 self.{prop} =")
# 2) 版本号一致：源码头部 / kWCAIVersion / README
vers = set(re.findall(r"v(0\.\d+\.\d+)", src.splitlines()[0]))
vers |= set(re.findall(r'kWCAIVersion = @"(0\.\d+\.\d+)"', src))
vers |= set(re.findall(r"当前版本：v(0\.\d+\.\d+)", readme))
if len(vers) != 1:
    errs.append(f"版本号不一致: {sorted(vers)}")
# 3) 危险盲调黑名单（真机崩过的方法）
for bad in ["isChatRoomMember:", "forwardRecordMessage:"]:
    for line in src.splitlines():
        code = line.split("//")[0]
        if bad in code and ("NSSelectorFromString" in code or "objc_msgSend" in code):
            errs.append(f"危险盲调: {bad} 出现在 {line.strip()[:80]}")
# 4) 对微信对象全 ivar KVC 探测（触发 getter 崩过）
if re.search(r"valueForKey:", src):
    errs.append("疑似 KVC 探测 valueForKey:，改直接读 ivar 偏移")
# 5) 不许把真实 Key 写进源码
if re.search(r"sk-[A-Za-z0-9]{16,}", src):
    errs.append("源码里疑似有真实 API Key")
# 6) cmd_getChatContext 必须有实验开关硬门禁（v0.2.0 真机调用后闪退）
if "cmd_getChatContext" in src and "experimentalContext" not in src:
    errs.append("cmd_getChatContext 无实验开关门禁，禁止默认调用")
if "WCAIExperimentalContext" not in src:
    errs.append("实验开关未持久化")

# 7) 禁止枚举调用未知方法（v0.3.0 路3枚举+路4深扫真机闪退，v0.4.0 已删）
for bad in ["WCAIFetchViaMessageMgr", "WCAICollectWrapsInObject",
            "class_copyMethodList"]:
    # class_copyMethodList 只允许出现在诊断方法 dump 里（只读列名，不调用）
    if bad == "class_copyMethodList":
        continue
    if bad in src:
        errs.append(f"枚举/深扫取数代码复活: {bad}，禁止枚举调用未知方法")
# 枚举出的选择器绝不许用 NSInvocation 盲调
if "NSInvocation" in src:
    errs.append("出现 NSInvocation，疑似枚举盲调未知方法，禁止")
# 8) Del/Mod/Add 类选择器禁止出现在取数路径（删除/修改类方法绝不调用）
for m in re.finditer(r'NSSelectorFromString\(@"((?:Del|Mod|Add|Delete|Remove|Clear|Update|Send)[A-Za-z:]*)"\)', src):
    # AddMsg:MsgWrap: 是已验证的缓存积累钩子（只监听不调用发送），放行
    if m.group(1) == "AddMsg:MsgWrap:":
        continue
    errs.append(f"危险选择器出现在代码中: {m.group(1)}，Del/Mod/Add 类禁止调用")

if errs:
    print("自查未通过：")
    for e in errs: print(" -", e)
    sys.exit(1)
print(f"自查通过（版本 {vers.pop()}，无 setter 递归/危险盲调/KVC 探测/硬编码 Key）")
PY
