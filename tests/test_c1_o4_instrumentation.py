"""Regression coverage for dashboard polling and client query diagnostics."""
import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))
from zxtouch.client import zxtouch  # noqa: E402


class QueryDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.device = zxtouch.__new__(zxtouch)
        self.output = io.StringIO()

    def test_image_success_and_error_preserve_result_and_exception(self):
        with patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": "1"}), contextlib.redirect_stdout(self.output), patch.object(self.device, "_ax_deadline") as deadline, patch.object(
                self.device, "_json_query", return_value={"matches": [{"score": 0.95}]}) as query:
            deadline.return_value.__enter__.return_value = None
            result = self.device.match_templates(["/secret/template.png"])
            self.assertEqual(result["matches"][0]["score"], 0.95)
            query.side_effect = RuntimeError("/secret/template.png")
            with self.assertRaisesRegex(RuntimeError, "/secret/template.png"):
                self.device.match_templates(["/secret/template.png"])
        text = self.output.getvalue()
        self.assertIn("find_image elapsedMs=", text)
        self.assertIn("templates=1 matches=1", text)
        self.assertIn("error=RuntimeError", text)
        self.assertNotIn("/secret", text)

    def test_ax_counts_and_budget_are_response_fields(self):
        tree = {"root": {}, "count": 4, "candidateCount": 3, "limitReached": True, "budgetMs": 2570}
        with contextlib.redirect_stdout(self.output), patch.object(self.device, "_retry_ax_query", return_value=tree) as query:
            self.assertIs(self.device.get_element_tree(budget_ms=3000), tree)
            query.side_effect = TimeoutError("/secret/tree")
            with self.assertRaisesRegex(TimeoutError, "/secret/tree"):
                self.device.get_element_tree(budget_ms=3000)
        text = self.output.getvalue()
        self.assertIn("count=4 candidateCount=3 limitReached=True budgetMs=2570 requestedBudgetMs=3000", text)
        self.assertIn("count=None candidateCount=None limitReached=None budgetMs=None requestedBudgetMs=3000 error=TimeoutError", text)
        self.assertNotIn("/secret", text)


class DashboardPollingTests(unittest.TestCase):
    def test_polling_contract(self):
        script = r"""
const fs = require('fs'), vm = require('vm'), assert = require('assert');
const html = fs.readFileSync(process.argv[1], 'utf8');
const js = html.match(/<script>([\s\S]*?)<\/script>/)[1];
new vm.Script(js);
const lines = js.split('\n');
function pick(prefix) { const line = lines.find(line => line.trim().startsWith(prefix)); assert(line, prefix); return line; }
const snippet = ['function requestPoll(', 'function poll(', 'function loadStatus(', 'function loadLogs('].map(pick).join('\n');
let now = 10000, pending, calls = [], timer, aborts = 0;
const polls = {status: {next:0, failures:0, interval:7000}, logs: {next:0, failures:0, interval:8000}};
const state = {rawLogs:''};
class AbortControllerMock { constructor() { this.signal = {aborted:false}; } abort() { this.signal.aborted = true; aborts++; pending.reject(new Error('aborted')); } }
const ctx = {polls, state, AbortController:AbortControllerMock, Date:{now:()=>now}, setTimeout:(fn,ms)=>{assert.strictEqual(ms,4000); timer=fn; return 1;}, clearTimeout:()=>{}, api:path=>{calls.push(path); return new Promise((resolve,reject)=>{pending={resolve,reject};});}, renderStatus:s=>{state.status=s;}, renderLogs:()=>{state.rendered=true;}};
vm.createContext(ctx); vm.runInContext(snippet, ctx);
(async()=>{
  const a=ctx.loadStatus(), b=ctx.loadStatus(); assert.strictEqual(a,b); assert.deepStrictEqual(calls,['/api/status']);
  pending.resolve({status:{serviceOnline:true}}); await a;
  assert.strictEqual(state.status.serviceOnline,true); assert.strictEqual(polls.status.next,17000);
  now=17000; const failed=ctx.loadStatus(); timer(); await assert.rejects(failed,/aborted/);
  assert.strictEqual(aborts,1); assert.strictEqual(polls.status.failures,1); assert.strictEqual(polls.status.next,31000);
  now=31000; const manual=ctx.loadStatus(); pending.reject(new Error('manual refresh failed')); await assert.rejects(manual,/manual refresh failed/);
  assert.strictEqual(polls.status.next,59000);
  const logs=ctx.loadLogs(); pending.resolve({logs:'line 1'}); await logs;
  assert.strictEqual(state.rawLogs,'line 1'); assert.strictEqual(polls.logs.next,39000);
  assert(js.includes("if (state.activeView === 'logs') poll('logs', loadLogs)"));
  assert(js.includes("await Promise.all([loadScripts(), loadStatus(), state.activeView === 'logs' ? loadLogs()"));
  assert(js.includes("status.cachedAt == null ? '等待首次状态'"));
  assert(js.includes('数据过期（${Number.isFinite(staleAge)'));
  assert(js.includes('const screen = status.screen || {}'));
  assert(js.includes('elements.socketState.textContent = stale ? connectionLabel'));
  console.log('polling contract PASS');
})().catch(error=>{console.error(error); process.exitCode=1;});
"""
        result = subprocess.run(["node", "-e", script, str(ROOT / "zxtouch" / "zxtouch" / "http" / "index.html")],
                                capture_output=True, text=True, encoding="utf-8", errors="replace", check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("polling contract PASS", result.stdout)

    def test_stale_status_rendering(self):
        script = r"""
const fs = require('fs'), vm = require('vm'), assert = require('assert');
const html = fs.readFileSync(process.argv[1], 'utf8');
const js = html.match(/<script>([\s\S]*?)<\/script>/)[1];
const renderer = js.match(/    function renderStatus\(status\) \{[\s\S]*?\n    \}/);
assert(renderer, 'renderStatus function');
const runButton = {dataset:{}, disabled:false};
const elements = new Proxy({scripts:{querySelectorAll:()=>[runButton]}, serviceDot:{classList:{toggle(name, active){this[name]=active;}}}}, {
  get(target, key) { if (!(key in target)) target[key]={textContent:'', className:'', hidden:false, disabled:false}; return target[key]; }
});
const state = {scripts:[], status:null};
const ctx = {elements, state, orientationNames:{'1':'竖屏'}, Number, Boolean, Math, String, Date};
vm.createContext(ctx); vm.runInContext(renderer[0], ctx);
assert(html.includes('id="resourceMetrics"') && html.includes('id="queueMetrics"'));
ctx.renderStatus({stale:true, uiStale:true, serviceOnline:true, cachedAt:100, staleAgeSeconds:12.9,
                  screen:{width:375,height:667}, battery:42, scriptPlaying:true,
                  diagnosticsSampledAt:1732900000, springBoardFDs:42, springBoardThreads:12,
                  socketClients:2, socketClientLimit:8, socketRejectedTotal:5,
                  queueLastMs:4, queueMaxMs:21, executionLastMs:11, executionMaxMs:90,
                  slowQueuedTasks:3, slowExecutingTasks:1, queueTaskCount:19});
assert.strictEqual(elements.connectionText.textContent,'数据过期（12秒）');
assert.strictEqual(elements.service.textContent,'数据过期（12秒）');
assert.strictEqual(elements.service.className,'data-value bad');
assert.strictEqual(elements.serviceDot.classList.online,false);
assert.strictEqual(elements.offlineBanner.hidden,false);
assert(elements.offlineBanner.textContent.includes('数据过期（12秒）'));
assert.strictEqual(elements.socketState.textContent,'数据过期（12秒）');
assert(elements.resourceMetrics.textContent.includes('FD 42 · 线程 12 · 连接 2/8 · 拒绝 5 · 最近采样 '));
assert.strictEqual(elements.queueMetrics.textContent,'排队 上次4ms/峰值21ms · 执行 上次11ms/峰值90ms · 慢队列 3 · 慢执行 1 · 任务 19');
assert.strictEqual(elements.stop.disabled,true);
assert.strictEqual(elements.recordStart.disabled,true);
assert.strictEqual(runButton.disabled,true);
ctx.renderStatus({stale:true, serviceOnline:true, cachedAt:null, staleAgeSeconds:null});
assert.strictEqual(elements.connectionText.textContent,'等待首次状态');
assert.strictEqual(elements.service.textContent,'等待首次状态');
assert.strictEqual(elements.offlineBanner.hidden,false);
assert.strictEqual(elements.screen.textContent,'-');
assert.strictEqual(elements.battery.textContent,'-');
assert.strictEqual(elements.serviceDot.classList.online,false);
assert.strictEqual(elements.resourceMetrics.textContent,'FD — · 线程 — · 连接 —/— · 拒绝 —');
assert.strictEqual(elements.queueMetrics.textContent,'排队 上次—ms/峰值—ms · 执行 上次—ms/峰值—ms · 慢队列 — · 慢执行 — · 任务 —');
ctx.renderStatus({stale:false, serviceOnline:true, screen:{width:375,height:667},
                  battery:75, scriptPlaying:true, diagnosticsSampledAt:1732900000,
                  springBoardFDs:0, springBoardThreads:null, socketClients:0,
                  socketClientLimit:8, socketRejectedTotal:0, queueLastMs:0,
                  queueMaxMs:0, executionLastMs:0, executionMaxMs:0,
                  slowQueuedTasks:0, slowExecutingTasks:0, queueTaskCount:0});
assert.strictEqual(elements.connectionText.textContent,'已连接');
assert.strictEqual(elements.service.textContent,'在线');
assert.strictEqual(elements.service.className,'data-value good');
assert.strictEqual(elements.serviceDot.classList.online,true);
assert.strictEqual(elements.offlineBanner.hidden,true);
assert.strictEqual(elements.resourceMetrics.textContent,'FD 0 · 线程 — · 连接 0/8 · 拒绝 0');
assert.strictEqual(elements.queueMetrics.textContent,'排队 上次0ms/峰值0ms · 执行 上次0ms/峰值0ms · 慢队列 0 · 慢执行 0 · 任务 0');
assert.strictEqual(elements.stop.disabled,false);
assert.strictEqual(runButton.disabled,false);
console.log('stale rendering PASS');
"""
        result = subprocess.run(["node", "-e", script, str(ROOT / "zxtouch" / "zxtouch" / "http" / "index.html")],
                                capture_output=True, text=True, encoding="utf-8", errors="replace", check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("stale rendering PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
