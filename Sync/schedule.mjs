import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

function loadConfig() {
  return JSON.parse(fs.readFileSync(path.join(__dirname, "config.json"), "utf8"));
}

function escapeXml(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

function resolveCurrentWindowsUser() {
  const userName = process.env.USERNAME || os.userInfo().username;
  const domain = process.env.USERDOMAIN;
  if (domain && userName && domain.toUpperCase() !== userName.toUpperCase()) {
    return `${domain}\\${userName}`;
  }
  return userName;
}

function buildTaskXml({ nodeExe, pullScript, workingDir, intervalMinutes, userId }) {
  const startBoundary = new Date(Date.now() + 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
  // WHY: LogonType S4U runs node.exe in a non-interactive background session with zero console popups
  // or taskbar flash, whereas InteractiveToken briefly opens a black terminal window every hour.
  return `<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Background market snapshot sync every ${intervalMinutes}m for PGS_Economy (WoW Forever).</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <Repetition>
        <Interval>PT${intervalMinutes}M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
      <StartBoundary>${startBoundary}</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>${escapeXml(userId)}</UserId>
      <LogonType>S4U</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>true</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT5M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>${escapeXml(nodeExe)}</Command>
      <Arguments>"${escapeXml(pullScript)}"</Arguments>
      <WorkingDirectory>${escapeXml(workingDir)}</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
`;
}

function installTask(config) {
  const lp = config.localPull || {};
  const taskName = lp.taskName || "PGS_Economy_MarketPull";
  const intervalMinutes = Math.max(15, Math.floor(Number(lp.taskIntervalMinutes ?? 60)));
  const pullScript = path.join(__dirname, "pull.mjs");

  const userId = resolveCurrentWindowsUser();
  const xml = buildTaskXml({
    nodeExe: process.execPath,
    pullScript,
    workingDir: __dirname,
    intervalMinutes,
    userId,
  });

  const tmpXml = path.join(__dirname, "task.tmp.xml");
  fs.writeFileSync(tmpXml, "\uFEFF" + xml, "utf16le");
  try {
    execFileSync("schtasks.exe", ["/Create", "/TN", taskName, "/XML", tmpXml, "/F"], {
      stdio: "inherit",
    });
    console.log(`Installed invisible background task "${taskName}" for ${userId} (S4U, every ${intervalMinutes}m, zero popups).`);
  } catch (err) {
    console.error("");
    console.error('[PGS_Economy schedule] Windows requires Administrator permission once to register invisible background (S4U) mode.');
    console.error('Please right-click Sync\\Install-Schedule.cmd and select "Run as administrator".');
    process.exitCode = 1;
  } finally {
    if (fs.existsSync(tmpXml)) {
      fs.unlinkSync(tmpXml);
    }
  }
}

function uninstallTask(config) {
  const lp = config.localPull || {};
  const taskName = lp.taskName || "PGS_Economy_MarketPull";
  execFileSync("schtasks.exe", ["/Delete", "/TN", taskName, "/F"], {
    stdio: "inherit",
  });
  console.log(`Removed scheduled task "${taskName}".`);
}

function main() {
  const action = process.argv[2];
  const config = loadConfig();
  if (action === "install") {
    installTask(config);
  } else if (action === "uninstall") {
    uninstallTask(config);
  } else {
    console.error("Usage: node schedule.mjs <install|uninstall>");
    process.exit(1);
  }
}

main();
