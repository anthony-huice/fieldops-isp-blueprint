/**
 * FieldOps Domain Engine — Core Validation & Multi-Tenant Business Rules
 * ======================================================================
 * Deterministic TypeScript domain rules for FTTH field operations & WMS:
 * 1. Serialized GPON ONU 12-char vendor serial & IEEE 802 MAC validation.
 * 2. Haversine GPS distance calculation between NAP splitter and premises.
 * 3. Handwritten SVG stroke validation & mandatory Kanban closure gates.
 * 4. Custody state machine transitions for serialized field hardware.
 */

export type WorkOrderPhase =
  | "SALES_INTAKE"
  | "TECHNICAL_FEASIBILITY"
  | "READY_TO_INSTALL"
  | "ASSIGNED_TO_CREW"
  | "IN_PROGRESS"
  | "PENDING_ACTIVATION"
  | "ACTIVE_SUBSCRIBER";

export type CustodyState =
  | "CENTRAL_WAREHOUSE"
  | "RECEIVED_AT_BRANCH"
  | "ASSIGNED_TO_TECH"
  | "INSTALLED_AT_CLIENT"
  | "RETURN_PENDING"
  | "RECOVERED_EQUIPMENT";

export interface GpsCoordinate {
  latitude: number;
  longitude: number;
  accuracyMeters: number;
}

export interface WorkOrderCard {
  id: string;
  tenantId: string;
  subscriberName: string;
  phase: WorkOrderPhase;
  assignedTechId?: string;
  napCoordinates?: GpsCoordinate;
  premisesCoordinates?: GpsCoordinate;
  evidenceUrls: string[];
  assignedSerials: string[];
  clientSignatureSvg?: string;
}

const MAC_ADDRESS_REGEX = /^([0-9A-Fa-f]{2}[:-]){5}([0-9A-Fa-f]{2})$/;
const GPON_SERIAL_REGEX = /^[A-Z]{4}[0-9A-F]{8}$/;

const ALLOWED_CUSTODY_TRANSITIONS: Record<CustodyState, readonly CustodyState[]> = {
  CENTRAL_WAREHOUSE: ["RECEIVED_AT_BRANCH", "ASSIGNED_TO_TECH"],
  RECEIVED_AT_BRANCH: ["ASSIGNED_TO_TECH", "CENTRAL_WAREHOUSE"],
  ASSIGNED_TO_TECH: ["INSTALLED_AT_CLIENT", "RETURN_PENDING"],
  INSTALLED_AT_CLIENT: ["RECOVERED_EQUIPMENT"],
  RETURN_PENDING: ["RECEIVED_AT_BRANCH", "CENTRAL_WAREHOUSE"],
  RECOVERED_EQUIPMENT: ["RECEIVED_AT_BRANCH", "CENTRAL_WAREHOUSE"],
};

export function canTransitionCustodyState(
  from: CustodyState,
  to: CustodyState
): boolean {
  return ALLOWED_CUSTODY_TRANSITIONS[from].includes(to);
}

/**
 * Validates IEEE 802 MAC address and GPON ONU 12-character vendor serial
 * (e.g., ZTEG1A2B3C4D, HWTC9F8E7D6C, ALCL00112233).
 */
export function validateHardwareIdentifiers(
  gponSerial: string,
  macAddress: string
): { valid: boolean; normalizedSerial: string; normalizedMac: string; error?: string } {
  const normalizedSerial = gponSerial.trim().toUpperCase();
  const normalizedMac = macAddress.trim().toUpperCase().replace(/-/g, ":");

  if (!GPON_SERIAL_REGEX.test(normalizedSerial)) {
    return {
      valid: false,
      normalizedSerial,
      normalizedMac,
      error: "GPON Serial must be 4 vendor letters + 8 hex digits (e.g., ZTEG1A2B3C4D).",
    };
  }

  if (!MAC_ADDRESS_REGEX.test(normalizedMac)) {
    return {
      valid: false,
      normalizedSerial,
      normalizedMac,
      error: "Invalid IEEE 802 MAC address format (expected XX:XX:XX:XX:XX:XX).",
    };
  }

  return { valid: true, normalizedSerial, normalizedMac };
}

/**
 * Computes the great-circle distance in meters between two GPS coordinates
 * using the Haversine formula to verify FTTH fiber drop length from NAP to home.
 */
export function calculateHaversineDistanceMeters(
  coordA: GpsCoordinate,
  coordB: GpsCoordinate
): number {
  const R = 6371000;
  const toRad = (deg: number) => (deg * Math.PI) / 180;

  const dLat = toRad(coordB.latitude - coordA.latitude);
  const dLon = toRad(coordB.longitude - coordA.longitude);

  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(coordA.latitude)) *
      Math.cos(toRad(coordB.latitude)) *
      Math.sin(dLon / 2) *
      Math.sin(dLon / 2);

  const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  return Math.round(R * c * 10) / 10;
}

/**
 * Validates that a captured SVG path string contains sufficient vector stroke points
 * (at least 1 Move and 4 Line commands) to represent a genuine handwritten signature.
 */
export function validateSignatureStrokeSvg(svgPathData: string): boolean {
  const cleaned = (svgPathData || "").trim();
  const moveCommands = (cleaned.match(/\bM\s*-?\d+(?:\.\d+)?[\s,]+-?\d+(?:\.\d+)?/gi) || []).length;
  const lineCommands = (cleaned.match(/\bL\s*-?\d+(?:\.\d+)?[\s,]+-?\d+(?:\.\d+)?/gi) || []).length;
  return moveCommands >= 1 && lineCommands >= 4;
}

/**
 * Enforces mandatory field gates before permitting a work order card to advance
 * to PENDING_ACTIVATION or ACTIVE_SUBSCRIBER.
 */
export function validateKanbanPhaseTransition(
  card: WorkOrderCard,
  targetPhase: WorkOrderPhase
): { allowed: boolean; reason?: string } {
  if (targetPhase === "PENDING_ACTIVATION" || targetPhase === "ACTIVE_SUBSCRIBER") {
    if (!card.napCoordinates || !card.premisesCoordinates) {
      return {
        allowed: false,
        reason: "Mandatory GPS coordinates (NAP box and customer premises) are missing.",
      };
    }
    if (card.evidenceUrls.length < 2) {
      return {
        allowed: false,
        reason: "At least 2 photographic evidences (NAP port & optical power meter) are required.",
      };
    }
    if (card.assignedSerials.length === 0) {
      return {
        allowed: false,
        reason: "At least 1 serialized ONU/Router must be linked from technician custody.",
      };
    }
    if (!card.clientSignatureSvg || !validateSignatureStrokeSvg(card.clientSignatureSvg)) {
      return {
        allowed: false,
        reason: "Valid handwritten customer SVG stroke signature is required for installation closure.",
      };
    }
  }
  return { allowed: true };
}
