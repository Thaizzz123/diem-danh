// Bản gộp 1 file độc lập cho Supabase Edge Function: qr-session
// Có thể copy-paste trực tiếp vào Supabase Dashboard > Edge Functions > Via Editor.
import { createClient, type SupabaseClient, type User } from 'npm:@supabase/supabase-js@2';


// --- _shared/cors.ts ---
/**
 * Cấu hình CORS an toàn cho Supabase Edge Functions.
 * Có thể đặt biến môi trường ALLOWED_ORIGINS (phân cách bằng dấu phẩy) trên Supabase Secrets
 * để giới hạn đúng domain GitHub Pages (ví dụ: https://username.github.io).
 */
function buildCorsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get('origin') ?? '';
  const allowedRaw = Deno.env.get('ALLOWED_ORIGINS')?.trim();

  let allowOrigin = '*';
  if (allowedRaw && allowedRaw.length > 0) {
    const allowedList = allowedRaw
      .split(',')
      .map((item) => item.trim().replace(/\/+$/, ''))
      .filter(Boolean);
    const normalizedOrigin = origin.replace(/\/+$/, '');
    if (allowedList.includes(normalizedOrigin)) {
      allowOrigin = normalizedOrigin;
    } else if (allowedList.length > 0) {
      allowOrigin = allowedList[0];
    }
  } else if (origin) {
    allowOrigin = origin;
  }

  return {
    'Access-Control-Allow-Origin': allowOrigin,
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Vary': 'Origin',
    'Cache-Control': 'no-store, no-cache, must-revalidate',
    'Referrer-Policy': 'no-referrer',
    'X-Content-Type-Options': 'nosniff',
  };
}

function handleCorsPreflight(req: Request): Response | null {
  if (req.method === 'OPTIONS') {
    return new Response(null, { status: 204, headers: buildCorsHeaders(req) });
  }
  return null;
}

function jsonResponse(
  req: Request,
  body: unknown,
  status = 200,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...buildCorsHeaders(req),
      'Content-Type': 'application/json; charset=utf-8',
    },
  });
}

// --- _shared/crypto.ts ---
/**
 * Tiện ích mật mã chạy trên Web Crypto API chuẩn của Deno.
 * - Sinh token ngẫu nhiên chuẩn CSPRNG mã hóa base64url (ngắn gọn, tối ưu mật độ QR).
 * - Băm SHA-256 trước khi lưu hoặc truy vấn database (không lưu raw token/IP/device ID).
 */

function generateOpaqueToken(byteLength = 16): string {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

async function sha256Hex(value: string): Promise<string> {
  const data = new TextEncoder().encode(value);
  const hashBuffer = await crypto.subtle.digest('SHA-256', data);
  const hashArray = Array.from(new Uint8Array(hashBuffer));
  return hashArray.map((b) => b.toString(16).padStart(2, '0')).join('');
}

function extractClientIp(req: Request): string | null {
  const candidates = [
    req.headers.get('cf-connecting-ip'),
    req.headers.get('x-real-ip'),
    req.headers.get('x-forwarded-for')?.split(',')[0]?.trim(),
  ];
  for (const ip of candidates) {
    if (ip && ip.length >= 3 && ip.length <= 64) {
      return ip;
    }
  }
  return null;
}

// --- _shared/supabase.ts ---
/**
 * Tạo Supabase client dùng Secret / Service Role key ở backend (Edge Function).
 * Key này được Supabase runtime tiêm sẵn, tuyệt đối không xuất hiện ở frontend.
 */
function createAdminClient(): SupabaseClient {
  const url = Deno.env.get('SUPABASE_URL');
  const serviceKey =
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ??
    Deno.env.get('SUPABASE_SECRET_KEY');

  if (!url || !serviceKey) {
    throw new Error('Thiếu cấu hình SUPABASE_URL hoặc SUPABASE_SERVICE_ROLE_KEY trên backend.');
  }

  return createClient(url, serviceKey, {
    auth: {
      persistSession: false,
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
  });
}

/**
 * Xác thực nghiêm ngặt JWT của lớp trưởng (admin) thông qua Supabase Auth API.
 * Tương thích cả HS256 cũ và ECC P-256 (ES256) mới của Supabase.
 */
async function requireAuthenticatedAdmin(
  req: Request,
  adminClient: SupabaseClient,
): Promise<{ user: User | null; errorMessage: string | null }> {
  const authHeader = req.headers.get('authorization') ?? req.headers.get('Authorization');
  if (!authHeader || !authHeader.startsWith('Bearer ')) {
    return { user: null, errorMessage: 'Thiếu mã xác thực phiên đăng nhập.' };
  }

  const jwt = authHeader.slice(7).trim();
  if (!jwt) {
    return { user: null, errorMessage: 'Mã xác thực phiên đăng nhập không hợp lệ.' };
  }

  const { data, error } = await adminClient.auth.getUser(jwt);
  if (error || !data.user) {
    return { user: null, errorMessage: 'Phiên đăng nhập đã hết hạn. Vui lòng đăng nhập lại.' };
  }

  return { user: data.user, errorMessage: null };
}

// --- _shared/validation.ts ---
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const OPAQUE_TOKEN_RE = /^[A-Za-z0-9_-]{16,128}$/;
const DEVICE_TOKEN_RE = /^[A-Za-z0-9_-]{16,128}$/;

function isUuid(value: unknown): value is string {
  return typeof value === 'string' && UUID_RE.test(value);
}

function isOpaqueToken(value: unknown): value is string {
  return typeof value === 'string' && OPAQUE_TOKEN_RE.test(value);
}

function normalizeDeviceToken(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return DEVICE_TOKEN_RE.test(trimmed) ? trimmed : null;
}

function sanitizeText(value: unknown, maxLen: number): string {
  if (typeof value !== 'string') return '';
  return value
    .normalize('NFC')
    .replace(/[\u0000-\u001F\u007F]/g, '')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, maxLen);
}

function sanitizeStudentCode(value: unknown): string {
  if (typeof value !== 'string') return '';
  return value
    .normalize('NFC')
    .replace(/[\u0000-\u001F\u007F]/g, '')
    .replace(/\s+/g, '')
    .trim()
    .slice(0, 64);
}

function getEnvInt(name: string, fallback: number, min: number, max: number): number {
  const raw = Deno.env.get(name);
  if (!raw) return fallback;
  const parsed = Number.parseInt(raw, 10);
  if (!Number.isFinite(parsed)) return fallback;
  return Math.max(min, Math.min(max, parsed));
}

// --- qr-session/index.ts ---
/**
 * Edge Function dành riêng cho LỚP TRƯỞNG (đã đăng nhập):
 * - start_or_resume: Mở phiên điểm danh mới hoặc trả về đúng phiên đang mở
 * - rotate_qr: Sinh token QR ngẫu nhiên mới (mặc định xoay mỗi 10s + 3s độ trễ mạng)
 * - extend: Gia hạn thời gian an toàn cho phiên đang mở
 * - end: Kết thúc và chốt phiên nguyên tử, vô hiệu hóa toàn bộ QR & vé
 * - cancel: Hủy phiên tạo nhầm
 */
Deno.serve(async (req: Request) => {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;

  if (req.method !== 'POST') {
    return jsonResponse(req, { ok: false, code: 'METHOD_NOT_ALLOWED', message: 'Phương thức không được hỗ trợ.' }, 405);
  }

  try {
    const adminClient = createAdminClient();
    const { user, errorMessage } = await requireAuthenticatedAdmin(req, adminClient);

    if (!user) {
      return jsonResponse(req, { ok: false, code: 'UNAUTHORIZED', message: errorMessage ?? 'Chưa đăng nhập.' }, 401);
    }

    let payload: Record<string, unknown>;
    try {
      payload = await req.json();
    } catch {
      return jsonResponse(req, { ok: false, code: 'INVALID_JSON', message: 'Dữ liệu yêu cầu không hợp lệ.' }, 400);
    }

    const action = typeof payload.action === 'string' ? payload.action : '';

    const qrRotationSeconds = getEnvInt('QR_ROTATION_SECONDS', 10, 5, 60);
    const qrGraceSeconds = getEnvInt('QR_GRACE_SECONDS', 3, 1, 10);
    const qrTtlSeconds = qrRotationSeconds + qrGraceSeconds;
    const defaultSessionTimeoutMinutes = getEnvInt('SESSION_TIMEOUT_MINUTES', 30, 5, 180);

    if (action === 'start_or_resume') {
      const classId = payload.class_id;
      if (!isUuid(classId)) {
        return jsonResponse(req, { ok: false, code: 'INVALID_CLASS_ID', message: 'Mã lớp không hợp lệ.' }, 400);
      }

      const timeoutMinutes =
        typeof payload.timeout_minutes === 'number' && Number.isFinite(payload.timeout_minutes)
          ? Math.max(5, Math.min(180, Math.round(payload.timeout_minutes)))
          : defaultSessionTimeoutMinutes;

      const { data: sessionResult, error: sessionErr } = await adminClient.rpc(
        'admin_start_or_resume_session',
        {
          p_owner_id: user.id,
          p_class_id: classId,
          p_timeout_minutes: timeoutMinutes,
        },
      );

      if (sessionErr) {
        return jsonResponse(req, { ok: false, code: 'SERVER_ERROR', message: 'Không thể khởi tạo phiên điểm danh.' }, 500);
      }

      if (!sessionResult?.ok) {
        return jsonResponse(req, sessionResult, 400);
      }

      // Cấp ngay mã QR đầu tiên trong cùng 1 lần gọi để giảm độ trễ mở màn hình chiếu
      const rawToken = generateOpaqueToken(16);
      const tokenHash = await sha256Hex(rawToken);
      const { data: qrResult, error: qrErr } = await adminClient.rpc(
        'admin_rotate_qr_token',
        {
          p_owner_id: user.id,
          p_session_id: sessionResult.session.id,
          p_token_hash: tokenHash,
          p_ttl_seconds: qrTtlSeconds,
        },
      );

      if (qrErr || !qrResult?.ok) {
        return jsonResponse(req, { ok: false, code: 'QR_ISSUE_FAILED', message: 'Không thể tạo mã QR ban đầu.' }, 500);
      }

      return jsonResponse(req, {
        ok: true,
        reused: sessionResult.reused,
        server_now: qrResult.server_now,
        rotation_seconds: qrRotationSeconds,
        grace_seconds: qrGraceSeconds,
        session: {
          ...sessionResult.session,
          checked_in_count: qrResult.checked_in_count,
          roster_count: qrResult.roster_count,
        },
        qr: {
          token: rawToken,
          expires_at: qrResult.token_expires_at,
        },
      });
    }

    if (action === 'rotate_qr') {
      const sessionId = payload.session_id;
      if (!isUuid(sessionId)) {
        return jsonResponse(req, { ok: false, code: 'INVALID_SESSION_ID', message: 'Mã buổi học không hợp lệ.' }, 400);
      }

      const rawToken = generateOpaqueToken(16);
      const tokenHash = await sha256Hex(rawToken);

      const { data, error } = await adminClient.rpc('admin_rotate_qr_token', {
        p_owner_id: user.id,
        p_session_id: sessionId,
        p_token_hash: tokenHash,
        p_ttl_seconds: qrTtlSeconds,
      });

      if (error) {
        return jsonResponse(req, { ok: false, code: 'SERVER_ERROR', message: 'Không thể làm mới mã QR.' }, 500);
      }

      if (!data?.ok) {
        return jsonResponse(req, data, 409);
      }

      return jsonResponse(req, {
        ok: true,
        server_now: data.server_now,
        rotation_seconds: qrRotationSeconds,
        grace_seconds: qrGraceSeconds,
        session_expires_at: data.session_expires_at,
        checked_in_count: data.checked_in_count,
        roster_count: data.roster_count,
        qr: {
          token: rawToken,
          expires_at: data.token_expires_at,
        },
      });
    }

    if (action === 'extend') {
      const sessionId = payload.session_id;
      if (!isUuid(sessionId)) {
        return jsonResponse(req, { ok: false, code: 'INVALID_SESSION_ID', message: 'Mã buổi học không hợp lệ.' }, 400);
      }

      const extraMinutes =
        typeof payload.extra_minutes === 'number' && Number.isFinite(payload.extra_minutes)
          ? Math.max(5, Math.min(60, Math.round(payload.extra_minutes)))
          : 15;

      const { data, error } = await adminClient.rpc('admin_extend_session', {
        p_owner_id: user.id,
        p_session_id: sessionId,
        p_extra_minutes: extraMinutes,
      });

      if (error) {
        return jsonResponse(req, { ok: false, code: 'SERVER_ERROR', message: 'Không thể gia hạn phiên điểm danh.' }, 500);
      }

      return jsonResponse(req, data, data?.ok ? 200 : 400);
    }

    if (action === 'end') {
      const sessionId = payload.session_id;
      if (!isUuid(sessionId)) {
        return jsonResponse(req, { ok: false, code: 'INVALID_SESSION_ID', message: 'Mã buổi học không hợp lệ.' }, 400);
      }

      const { data, error } = await adminClient.rpc('admin_end_session', {
        p_owner_id: user.id,
        p_session_id: sessionId,
      });

      if (error) {
        return jsonResponse(req, { ok: false, code: 'SERVER_ERROR', message: 'Không thể kết thúc phiên điểm danh.' }, 500);
      }

      return jsonResponse(req, data, data?.ok ? 200 : 400);
    }

    if (action === 'cancel') {
      const sessionId = payload.session_id;
      if (!isUuid(sessionId)) {
        return jsonResponse(req, { ok: false, code: 'INVALID_SESSION_ID', message: 'Mã buổi học không hợp lệ.' }, 400);
      }

      const reason = sanitizeText(payload.reason, 300) || null;
      const { data, error } = await adminClient.rpc('admin_cancel_session', {
        p_owner_id: user.id,
        p_session_id: sessionId,
        p_reason: reason,
      });

      if (error) {
        return jsonResponse(req, { ok: false, code: 'SERVER_ERROR', message: 'Không thể hủy phiên điểm danh.' }, 500);
      }

      return jsonResponse(req, data, data?.ok ? 200 : 400);
    }

    return jsonResponse(req, { ok: false, code: 'UNKNOWN_ACTION', message: 'Thao tác không hợp lệ.' }, 400);
  } catch {
    return jsonResponse(
      req,
      { ok: false, code: 'INTERNAL_ERROR', message: 'Máy chủ tạm thời không phản hồi. Vui lòng thử lại.' },
      500,
    );
  }
});
