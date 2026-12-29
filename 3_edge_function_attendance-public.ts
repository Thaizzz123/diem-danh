// Bản gộp 1 file độc lập cho Supabase Edge Function: attendance-public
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

// --- attendance-public/index.ts ---
/**
 * Edge Function công khai cho SINH VIÊN điểm danh (không yêu cầu đăng nhập):
 * - claim_ticket: Xác thực QR token ngắn hạn và cấp vé cá nhân 90 giây
 * - submit: Xác thực vé cá nhân + đối chiếu họ tên/MSSV + ghi nhận nguyên tử
 *
 * Bảo mật:
 * - Không bao giờ ghi log họ tên, MSSV hay raw token.
 * - Không bao giờ trả về danh sách sinh viên hay họ tên thật khi nhập sai.
 */
Deno.serve(async (req: Request) => {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;

  if (req.method !== 'POST') {
    return jsonResponse(req, { ok: false, code: 'METHOD_NOT_ALLOWED', message: 'Phương thức không được hỗ trợ.' }, 405);
  }

  try {
    let payload: Record<string, unknown>;
    try {
      payload = await req.json();
    } catch {
      return jsonResponse(req, { ok: false, code: 'INVALID_JSON', message: 'Dữ liệu gửi lên không hợp lệ.' }, 400);
    }

    const action = typeof payload.action === 'string' ? payload.action : '';
    const adminClient = createAdminClient();
    const ticketTtlSeconds = getEnvInt('TICKET_TTL_SECONDS', 90, 30, 180);

    const ip = extractClientIp(req);
    const ipHash = ip ? await sha256Hex(`ip:${ip}`) : null;
    const rawDeviceToken = normalizeDeviceToken(payload.device_token);
    const deviceHash = rawDeviceToken ? await sha256Hex(`dev:${rawDeviceToken}`) : null;

    if (action === 'claim_ticket') {
      const qrToken = payload.token;
      if (!isOpaqueToken(qrToken)) {
        return jsonResponse(
          req,
          { ok: false, code: 'QR_INVALID', message: 'Mã QR không hợp lệ hoặc đã hết hạn. Vui lòng quét lại mã mới trên màn hình.' },
          400,
        );
      }

      const tokenHash = await sha256Hex(qrToken);
      const rawTicket = generateOpaqueToken(24);
      const ticketHash = await sha256Hex(rawTicket);

      const { data, error } = await adminClient.rpc('public_claim_ticket', {
        p_token_hash: tokenHash,
        p_ticket_hash: ticketHash,
        p_device_hash: deviceHash,
        p_ip_hash: ipHash,
        p_ticket_ttl_seconds: ticketTtlSeconds,
      });

      if (error) {
        return jsonResponse(
          req,
          { ok: false, code: 'SERVER_ERROR', message: 'Máy chủ tạm thời không phản hồi. Vui lòng thử lại.' },
          503,
        );
      }

      if (!data?.ok) {
        const status = data?.code === 'RATE_LIMITED' ? 429 : 400;
        return jsonResponse(req, data, status);
      }

      return jsonResponse(req, {
        ok: true,
        ticket: rawTicket,
        ticket_expires_at: data.ticket_expires_at,
        server_now: data.server_now,
        session: data.session,
      });
    }

    if (action === 'submit') {
      const rawTicket = payload.ticket;
      if (!isOpaqueToken(rawTicket)) {
        return jsonResponse(
          req,
          { ok: false, code: 'TICKET_INVALID', message: 'Vé điểm danh không hợp lệ. Vui lòng quét lại mã QR.' },
          400,
        );
      }

      const fullName = sanitizeText(payload.full_name, 150);
      const studentCode = sanitizeStudentCode(payload.student_code);

      if (fullName.length < 2) {
        return jsonResponse(
          req,
          { ok: false, code: 'INVALID_INPUT', message: 'Vui lòng nhập đầy đủ họ và tên.' },
          400,
        );
      }

      if (studentCode.length < 2) {
        return jsonResponse(
          req,
          { ok: false, code: 'INVALID_INPUT', message: 'Vui lòng nhập mã số sinh viên.' },
          400,
        );
      }

      const ticketHash = await sha256Hex(rawTicket);
      const { data, error } = await adminClient.rpc('public_submit_attendance', {
        p_ticket_hash: ticketHash,
        p_full_name: fullName,
        p_student_code: studentCode,
        p_device_hash: deviceHash,
        p_ip_hash: ipHash,
      });

      if (error) {
        return jsonResponse(
          req,
          { ok: false, code: 'SERVER_ERROR', message: 'Máy chủ tạm thời không phản hồi. Dữ liệu bạn nhập vẫn được giữ lại, hãy thử bấm gửi lại.' },
          503,
        );
      }

      if (!data?.ok) {
        const status = data?.code === 'RATE_LIMITED' ? 429 : 400;
        return jsonResponse(req, data, status);
      }

      return jsonResponse(req, data, 200);
    }

    return jsonResponse(req, { ok: false, code: 'UNKNOWN_ACTION', message: 'Yêu cầu không hợp lệ.' }, 400);
  } catch {
    return jsonResponse(
      req,
      { ok: false, code: 'SERVER_ERROR', message: 'Máy chủ tạm thời không phản hồi. Vui lòng thử lại.' },
      503,
    );
  }
});
