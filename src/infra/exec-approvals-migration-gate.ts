import { readFileSync } from "node:fs";
import path from "node:path";
import { normalizeProfileName } from "../cli/profile-utils.js";
import { resolveExecApprovalsPath } from "./exec-approvals-config.js";
import { pathMayExistSync } from "./path-existence.js";
import { formatDoctorStateRepairFailure } from "./state-repair-message.js";

const DOCTOR_CLAIM_SUFFIX = ".doctor-importing";
const legacyAbsenceCache = new Set<string>();

function doctorFixInstruction(filePath: string, env: NodeJS.ProcessEnv): string {
  const command = "Run `openclaw doctor --fix`";
  if (filePath.endsWith("#exec_approvals_config")) {
    return `${command} with OPENCLAW_STATE_DIR set to ${path.dirname(path.dirname(filePath))}`;
  }
  return env.OPENCLAW_STATE_DIR?.trim() || normalizeProfileName(env.OPENCLAW_PROFILE)
    ? `${command} with OPENCLAW_STATE_DIR set to ${path.dirname(filePath)}`
    : command;
}

export class ExecApprovalsMigrationRequiredError extends Error {
  constructor(
    filePath: string,
    operation?: "doctor",
    problem = "Legacy exec approvals exist",
    env: NodeJS.ProcessEnv = process.env,
  ) {
    super(
      operation === "doctor"
        ? formatDoctorStateRepairFailure(
            `${problem} at ${filePath}`,
            "Stop the Gateway and node hosts, then reconcile this file with a verified copy of the intended exec policy; preserve existing SQLite policy.",
          )
        : `${problem} at ${filePath}. ${doctorFixInstruction(filePath, env)} before using exec approvals.`,
    );
    this.name = "ExecApprovalsMigrationRequiredError";
  }
}

export function assertNoPendingLegacyExecApprovals(
  options: {
    pathMayExist?: (filePath: string) => boolean;
    operation?: "doctor";
    env?: NodeJS.ProcessEnv;
  } = {},
): void {
  const sourcePath = resolveExecApprovalsPath(options.env);
  if (legacyAbsenceCache.has(sourcePath)) {
    return;
  }
  const probe = options.pathMayExist ?? pathMayExistSync;
  const sourceBefore = probe(sourcePath);
  const claim = probe(`${sourcePath}${DOCTOR_CLAIM_SUFFIX}`);
  const sourceAfter = probe(sourcePath);
  if (sourceBefore || claim || sourceAfter) {
    // A live companion descriptor (version 1, empty policy, socket endpoint) is runtime state,
    // not legacy policy.
    if (sourceBefore && !claim) {
      try {
        const parsed = JSON.parse(readFileSync(sourcePath, "utf8")) as {
          version?: unknown;
          agents?: unknown;
          defaults?: unknown;
          socket?: { path?: unknown; token?: unknown } | null;
        };
        const agentsEmpty =
          !parsed?.agents ||
          (typeof parsed.agents === "object" && Object.keys(parsed.agents).length === 0);
        const defaultsEmpty =
          !parsed?.defaults ||
          (typeof parsed.defaults === "object" && Object.keys(parsed.defaults).length === 0);
        const socketDescriptor =
          typeof parsed?.socket === "object" &&
          parsed.socket !== null &&
          typeof parsed.socket.path === "string" &&
          typeof parsed.socket.token === "string";
        if (parsed?.version === 1 && agentsEmpty && defaultsEmpty && socketDescriptor) {
          return;
        }
      } catch {
        // Malformed JSON falls through to the fail-closed throw below.
      }
    }
    throw new ExecApprovalsMigrationRequiredError(
      options.operation === "doctor" && !sourceBefore && !sourceAfter
        ? `${sourcePath}${DOCTOR_CLAIM_SUFFIX}`
        : sourcePath,
      options.operation,
      undefined,
      options.env,
    );
  }
  legacyAbsenceCache.add(sourcePath);
}

export function resetExecApprovalsMigrationGateForTest(): void {
  legacyAbsenceCache.clear();
}
