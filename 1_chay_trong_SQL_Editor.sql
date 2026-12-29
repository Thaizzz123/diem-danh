-- ============================================================================
-- FILE GỘP CÀI ĐẶT TOÀN BỘ DATABASE SUPABASE (001 + 002 + 003)
-- Đã kiểm chứng chạy trực tiếp trên PostgreSQL 17 và chạy lại nhiều lần không lỗi.
-- LƯU Ý: Chỉ chạy file này 1 lần khi cài đặt mới (nó sẽ tạo mới sạch 10 bảng ứng dụng).
-- ============================================================================

BEGIN;

-- Dọn sạch trạng thái dở dang nếu các lần chạy thử trước đó bị dừng giữa chừng
DROP TABLE IF EXISTS
  public.rate_limit_events,
  public.attendance_audit_logs,
  public.attendance_tickets,
  public.attendance_records,
  public.qr_tokens,
  public.session_members,
  public.attendance_sessions,
  public.class_members,
  public.students,
  public.classes
CASCADE;

-- ============================================================================
-- MIGRATION 001: CẤU TRÚC CƠ SỞ DỮ LIỆU CHÍNH (INITIAL SCHEMA)
-- Ứng dụng: Điểm danh sinh viên bằng mã QR động
-- Lưu ý: Toàn bộ cột thời gian dùng timestamptz (UTC), hiển thị theo Asia/Ho_Chi_Minh.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ----------------------------------------------------------------------------
-- Hàm tiện ích: Chuẩn hóa MSSV (giữ nguyên số 0 đầu, chỉ trim & viết hoa)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.normalize_student_code(input_code text)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
SET search_path = public
AS $$
  SELECT UPPER(REGEXP_REPLACE(BTRIM(input_code), '\s+', '', 'g'));
$$;

-- ----------------------------------------------------------------------------
-- Hàm tiện ích: Chuẩn hóa họ tên tiếng Việt để đối chiếu không phân biệt hoa/thường & dấu
-- Xử lý đầy đủ bảng chữ cái tiếng Việt (bao gồm đ/Đ) mà không phụ thuộc extension ngoài.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.normalize_vi_name(input_name text)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
SET search_path = public
AS $$
  SELECT LOWER(
    REGEXP_REPLACE(
      BTRIM(
        TRANSLATE(
          normalize(input_name, NFC),
          'ÁÀẢÃẠĂẮẰẲẴẶÂẤẦẨẪẬÉÈẺẼẸÊẾỀỂỄỆÍÌỈĨỊÓÒỎÕỌÔỐỒỔỖỘƠỚỜỞỠỢÚÙỦŨỤƯỨỪỬỮỰÝỲỶỸỴĐáàảãạăắằẳẵặâấầẩẫậéèẻẽẹêếềểễệíìỉĩịóòỏõọôốồổỗộơớờởỡợúùủũụưứừửữựýỳỷỹỵđ',
          'aaaaaaaaaaaaaaaaaeeeeeeeeeeeiiiiiooooooooooooooooouuuuuuuuuuuyyyyydaaaaaaaaaaaaaaaaaeeeeeeeeeeeiiiiiooooooooooooooooouuuuuuuuuuuyyyyyd'
        )
      ),
      '\s+',
      ' ',
      'g'
    )
  );
$$;

-- ----------------------------------------------------------------------------
-- Hàm trigger tự động cập nhật updated_at
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- ============================================================================
-- 1. BẢNG classes: Quản lý các lớp học phần của lớp trưởng
-- ============================================================================
CREATE TABLE public.classes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  subject_name text NOT NULL CHECK (char_length(BTRIM(subject_name)) BETWEEN 1 AND 200),
  class_code text NOT NULL CHECK (char_length(BTRIM(class_code)) BETWEEN 1 AND 100),
  semester text CHECK (semester IS NULL OR char_length(BTRIM(semester)) <= 100),
  has_official_roster boolean NOT NULL DEFAULT false,
  archived_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_classes_owner_active ON public.classes (owner_id, created_at DESC)
  WHERE deleted_at IS NULL;
CREATE INDEX idx_classes_owner_deleted ON public.classes (owner_id, deleted_at DESC)
  WHERE deleted_at IS NOT NULL;

CREATE TRIGGER trg_classes_updated_at
  BEFORE UPDATE ON public.classes
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 2. BẢNG students: Hồ sơ sinh viên theo phạm vi tài khoản lớp trưởng
-- Hỗ trợ cùng 1 MSSV tham gia nhiều lớp học phần khác nhau.
-- ============================================================================
CREATE TABLE public.students (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  student_code text NOT NULL CHECK (char_length(BTRIM(student_code)) BETWEEN 1 AND 64),
  normalized_student_code text GENERATED ALWAYS AS (public.normalize_student_code(student_code)) STORED,
  last_name text NOT NULL DEFAULT '' CHECK (char_length(last_name) <= 150),
  first_name text NOT NULL CHECK (char_length(BTRIM(first_name)) BETWEEN 1 AND 100),
  full_name text GENERATED ALWAYS AS (
    CASE WHEN BTRIM(last_name) = '' THEN BTRIM(first_name) WHEN BTRIM(first_name) = '' THEN BTRIM(last_name) ELSE BTRIM(last_name) || ' ' || BTRIM(first_name) END
  ) STORED,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_students_owner_code UNIQUE (owner_id, normalized_student_code)
);

CREATE INDEX idx_students_owner_code ON public.students (owner_id, normalized_student_code);

CREATE TRIGGER trg_students_updated_at
  BEFORE UPDATE ON public.students
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 3. BẢNG class_members: Danh sách sinh viên từng lớp, giữ thứ tự gốc & thời gian tham gia
-- ============================================================================
CREATE TABLE public.class_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  class_id uuid NOT NULL REFERENCES public.classes(id) ON DELETE CASCADE,
  student_id uuid NOT NULL REFERENCES public.students(id) ON DELETE RESTRICT,
  order_index integer NOT NULL CHECK (order_index >= 1),
  student_code text NOT NULL CHECK (char_length(BTRIM(student_code)) BETWEEN 1 AND 64),
  normalized_student_code text GENERATED ALWAYS AS (public.normalize_student_code(student_code)) STORED,
  last_name text NOT NULL DEFAULT '' CHECK (char_length(last_name) <= 150),
  first_name text NOT NULL CHECK (char_length(BTRIM(first_name)) BETWEEN 1 AND 100),
  full_name text GENERATED ALWAYS AS (
    CASE WHEN BTRIM(last_name) = '' THEN BTRIM(first_name) WHEN BTRIM(first_name) = '' THEN BTRIM(last_name) ELSE BTRIM(last_name) || ' ' || BTRIM(first_name) END
  ) STORED,
  joined_at timestamptz NOT NULL DEFAULT now(),
  left_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_class_members_class_student UNIQUE (class_id, student_id),
  CONSTRAINT uq_class_members_class_code UNIQUE (class_id, normalized_student_code)
);

CREATE INDEX idx_class_members_class_order ON public.class_members (class_id, order_index ASC);
CREATE INDEX idx_class_members_class_active ON public.class_members (class_id, order_index ASC)
  WHERE left_at IS NULL;

CREATE TRIGGER trg_class_members_updated_at
  BEFORE UPDATE ON public.class_members
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 4. BẢNG attendance_sessions: Từng buổi điểm danh (hỗ trợ nhiều buổi trong cùng một ngày)
-- Trạng thái:
--   - active: đang mở nhận điểm danh
--   - expired_pending: quá thời hạn an toàn (mặc định 30 phút), chờ lớp trưởng kiểm tra & chốt/hủy
--   - completed: đã chốt chính thức, tính vào số buổi và số lần vắng
--   - cancelled: buổi tạo nhầm đã hủy, không tính vào số buổi hoặc số lần vắng
-- ============================================================================
CREATE TABLE public.attendance_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  class_id uuid NOT NULL REFERENCES public.classes(id) ON DELETE CASCADE,
  session_number integer NOT NULL CHECK (session_number >= 1),
  session_date date NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'expired_pending', 'completed', 'cancelled')),
  has_roster_snapshot boolean NOT NULL DEFAULT false,
  started_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  ended_at timestamptz,
  cancelled_at timestamptz,
  cancel_reason text,
  note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Đảm bảo mỗi lớp tại một thời điểm CHỈ có tối đa 1 phiên đang hoạt động (chống double-click / mở nhiều tab)
CREATE UNIQUE INDEX idx_sessions_one_active_per_class
  ON public.attendance_sessions (class_id)
  WHERE status = 'active';

-- Đảm bảo số thứ tự buổi học không trùng trong các phiên hợp lệ của cùng lớp
CREATE UNIQUE INDEX idx_sessions_class_number_valid
  ON public.attendance_sessions (class_id, session_number)
  WHERE status != 'cancelled';

CREATE INDEX idx_sessions_class_date ON public.attendance_sessions (class_id, session_date ASC, session_number ASC);
CREATE INDEX idx_sessions_owner_status ON public.attendance_sessions (owner_id, status);

CREATE TRIGGER trg_attendance_sessions_updated_at
  BEFORE UPDATE ON public.attendance_sessions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 5. BẢNG session_members: Chụp nhanh danh sách sinh viên thuộc diện phải tham gia của từng buổi
-- Bảo toàn tuyệt đối lịch sử khi sinh viên thêm mới / chuyển lớp giữa học kỳ.
-- ============================================================================
CREATE TABLE public.session_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  session_id uuid NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  class_member_id uuid REFERENCES public.class_members(id) ON DELETE SET NULL,
  student_id uuid REFERENCES public.students(id) ON DELETE SET NULL,
  order_index integer NOT NULL CHECK (order_index >= 1),
  student_code text NOT NULL,
  normalized_student_code text GENERATED ALWAYS AS (public.normalize_student_code(student_code)) STORED,
  last_name text NOT NULL DEFAULT '',
  first_name text NOT NULL,
  full_name text GENERATED ALWAYS AS (
    CASE WHEN BTRIM(last_name) = '' THEN BTRIM(first_name) WHEN BTRIM(first_name) = '' THEN BTRIM(last_name) ELSE BTRIM(last_name) || ' ' || BTRIM(first_name) END
  ) STORED,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_session_members_session_code UNIQUE (session_id, normalized_student_code)
);

CREATE INDEX idx_session_members_session_order ON public.session_members (session_id, order_index ASC);

-- ============================================================================
-- 6. BẢNG qr_tokens: Token QR ngắn hạn (lưu dạng SHA-256 hash, tự dọn dẹp khi xoay vòng)
-- ============================================================================
CREATE TABLE public.qr_tokens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  token_hash text NOT NULL UNIQUE,
  issued_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz
);

CREATE INDEX idx_qr_tokens_session_expires ON public.qr_tokens (session_id, expires_at DESC);

-- ============================================================================
-- 7. BẢNG attendance_records: Bản ghi điểm danh chính thức (có ràng buộc chống trùng MSSV ở DB)
-- ============================================================================
CREATE TABLE public.attendance_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  session_id uuid NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  session_member_id uuid REFERENCES public.session_members(id) ON DELETE SET NULL,
  class_member_id uuid REFERENCES public.class_members(id) ON DELETE SET NULL,
  student_id uuid REFERENCES public.students(id) ON DELETE SET NULL,
  student_code text NOT NULL,
  normalized_student_code text GENERATED ALWAYS AS (public.normalize_student_code(student_code)) STORED,
  submitted_full_name text NOT NULL,
  status text NOT NULL DEFAULT 'present' CHECK (status IN ('present', 'absent')),
  source text NOT NULL DEFAULT 'qr' CHECK (source IN ('qr', 'manual')),
  is_roster_verified boolean NOT NULL DEFAULT true,
  receipt_code text NOT NULL,
  ticket_id uuid,
  device_hash text,
  checked_in_at timestamptz NOT NULL DEFAULT now(),
  original_status text NOT NULL DEFAULT 'present' CHECK (original_status IN ('present', 'absent')),
  original_checked_in_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uq_attendance_records_session_code UNIQUE (session_id, normalized_student_code)
);

-- Chống 1 trình duyệt/thiết bị điểm danh hộ cho nhiều MSSV qua QR trong cùng một buổi học
CREATE UNIQUE INDEX idx_attendance_records_session_device_qr
  ON public.attendance_records (session_id, device_hash)
  WHERE device_hash IS NOT NULL AND status = 'present' AND source = 'qr';

CREATE INDEX idx_attendance_records_session_status ON public.attendance_records (session_id, status);
CREATE INDEX idx_attendance_records_owner_session ON public.attendance_records (owner_id, session_id);

CREATE TRIGGER trg_attendance_records_updated_at
  BEFORE UPDATE ON public.attendance_records
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ============================================================================
-- 8. BẢNG attendance_tickets: Vé điểm danh cá nhân 90 giây (dùng đúng 1 lần thành công)
-- ============================================================================
CREATE TABLE public.attendance_tickets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  qr_token_id uuid REFERENCES public.qr_tokens(id) ON DELETE SET NULL,
  ticket_hash text NOT NULL UNIQUE,
  device_hash text,
  ip_hash text,
  issued_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  used_at timestamptz,
  revoked_at timestamptz,
  failed_attempts integer NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
  attendance_record_id uuid REFERENCES public.attendance_records(id) ON DELETE SET NULL
);

CREATE INDEX idx_attendance_tickets_session ON public.attendance_tickets (session_id, expires_at DESC);

ALTER TABLE public.attendance_records
  ADD CONSTRAINT fk_attendance_records_ticket
  FOREIGN KEY (ticket_id) REFERENCES public.attendance_tickets(id) ON DELETE SET NULL;

-- ============================================================================
-- 9. BẢNG attendance_audit_logs: Lịch sử điều chỉnh thủ công (chỉ thêm mới, không xóa dấu vết)
-- ============================================================================
CREATE TABLE public.attendance_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  class_id uuid NOT NULL REFERENCES public.classes(id) ON DELETE CASCADE,
  session_id uuid NOT NULL REFERENCES public.attendance_sessions(id) ON DELETE CASCADE,
  attendance_record_id uuid REFERENCES public.attendance_records(id) ON DELETE SET NULL,
  student_code text NOT NULL,
  student_full_name text NOT NULL,
  previous_status text NOT NULL CHECK (previous_status IN ('present', 'absent')),
  new_status text NOT NULL CHECK (new_status IN ('present', 'absent')),
  reason text NOT NULL CHECK (char_length(BTRIM(reason)) BETWEEN 2 AND 500),
  changed_by uuid NOT NULL REFERENCES auth.users(id),
  changed_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_audit_logs_class_time ON public.attendance_audit_logs (class_id, changed_at DESC);
CREATE INDEX idx_audit_logs_session_time ON public.attendance_audit_logs (session_id, changed_at DESC);

-- ============================================================================
-- 10. BẢNG rate_limit_events: Giới hạn tần suất hợp lý cho endpoint công khai (không chặn cứng IP lớp)
-- ============================================================================
CREATE TABLE public.rate_limit_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  bucket_key text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX idx_rate_limit_bucket_time ON public.rate_limit_events (bucket_key, created_at DESC);

-- ============================================================================
-- BẬT SUPABASE REALTIME CHỈ CHO BẢNG attendance_records (trang chiếu QR của admin)
-- ============================================================================
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    IF NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = 'attendance_records'
    ) THEN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.attendance_records;
    END IF;
  END IF;
END;
$$;


-- ============================================================================
-- MIGRATION 002: ROW LEVEL SECURITY (RLS) & NGUYÊN TẮC QUYỀN TỐI THIỂU
-- Nguyên tắc:
--   1. Người dùng ẩn danh (anon) KHÔNG có bất kỳ quyền SELECT/INSERT/UPDATE/DELETE nào trên tất cả các bảng.
--   2. Tài khoản lớp trưởng (authenticated) chỉ xem/sửa dữ liệu có owner_id = auth.uid().
--   3. Các bảng nội bộ (qr_tokens, attendance_tickets, rate_limit_events) chỉ backend (service_role) truy cập.
--   4. attendance_audit_logs là append-only (chỉ SELECT và INSERT, không UPDATE/DELETE).
-- ============================================================================

-- Thu hồi toàn bộ quyền mặc định đối với vai trò anon và public
REVOKE ALL ON TABLE
  public.classes,
  public.students,
  public.class_members,
  public.attendance_sessions,
  public.session_members,
  public.attendance_records,
  public.qr_tokens,
  public.attendance_tickets,
  public.attendance_audit_logs,
  public.rate_limit_events
FROM anon, PUBLIC;

-- Thu hồi quyền trực tiếp của authenticated trên các bảng bảo mật nội bộ
REVOKE ALL ON TABLE
  public.qr_tokens,
  public.attendance_tickets,
  public.rate_limit_events
FROM authenticated;

-- Cấp quyền tối thiểu cần thiết cho authenticated trên các bảng nghiệp vụ
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
  public.classes,
  public.students,
  public.class_members,
  public.attendance_sessions,
  public.session_members,
  public.attendance_records
TO authenticated;

-- Audit log chỉ cho phép đọc và ghi mới, tuyệt đối không sửa/xóa dấu vết
REVOKE UPDATE, DELETE ON TABLE public.attendance_audit_logs FROM authenticated;
GRANT SELECT, INSERT ON TABLE public.attendance_audit_logs TO authenticated;

-- Đảm bảo service_role (Edge Functions) luôn có đủ quyền trên toàn bộ bảng và sequence
GRANT ALL ON TABLE
  public.classes,
  public.students,
  public.class_members,
  public.attendance_sessions,
  public.session_members,
  public.attendance_records,
  public.qr_tokens,
  public.attendance_tickets,
  public.attendance_audit_logs,
  public.rate_limit_events
TO service_role;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO service_role;

-- Bật và ép buộc RLS trên toàn bộ 10 bảng
ALTER TABLE public.classes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.classes FORCE ROW LEVEL SECURITY;

ALTER TABLE public.students ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.students FORCE ROW LEVEL SECURITY;

ALTER TABLE public.class_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.class_members FORCE ROW LEVEL SECURITY;

ALTER TABLE public.attendance_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_sessions FORCE ROW LEVEL SECURITY;

ALTER TABLE public.session_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.session_members FORCE ROW LEVEL SECURITY;

ALTER TABLE public.attendance_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_records FORCE ROW LEVEL SECURITY;

ALTER TABLE public.qr_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.qr_tokens FORCE ROW LEVEL SECURITY;

ALTER TABLE public.attendance_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_tickets FORCE ROW LEVEL SECURITY;

ALTER TABLE public.attendance_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_audit_logs FORCE ROW LEVEL SECURITY;

ALTER TABLE public.rate_limit_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rate_limit_events FORCE ROW LEVEL SECURITY;

-- ============================================================================
-- POLICIES CHO LỚP TRƯỞNG (authenticated, ràng buộc owner_id = auth.uid())
-- ============================================================================

-- 1. classes
CREATE POLICY "classes_owner_select" ON public.classes
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "classes_owner_insert" ON public.classes
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "classes_owner_update" ON public.classes
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "classes_owner_delete" ON public.classes
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 2. students
CREATE POLICY "students_owner_select" ON public.students
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "students_owner_insert" ON public.students
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "students_owner_update" ON public.students
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "students_owner_delete" ON public.students
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 3. class_members
CREATE POLICY "class_members_owner_select" ON public.class_members
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "class_members_owner_insert" ON public.class_members
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM public.classes c
      WHERE c.id = class_id AND c.owner_id = auth.uid()
    )
  );

CREATE POLICY "class_members_owner_update" ON public.class_members
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "class_members_owner_delete" ON public.class_members
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 4. attendance_sessions
CREATE POLICY "attendance_sessions_owner_select" ON public.attendance_sessions
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "attendance_sessions_owner_insert" ON public.attendance_sessions
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM public.classes c
      WHERE c.id = class_id AND c.owner_id = auth.uid()
    )
  );

CREATE POLICY "attendance_sessions_owner_update" ON public.attendance_sessions
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "attendance_sessions_owner_delete" ON public.attendance_sessions
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 5. session_members
CREATE POLICY "session_members_owner_select" ON public.session_members
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "session_members_owner_insert" ON public.session_members
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM public.attendance_sessions s
      WHERE s.id = session_id AND s.owner_id = auth.uid()
    )
  );

CREATE POLICY "session_members_owner_update" ON public.session_members
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "session_members_owner_delete" ON public.session_members
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 6. attendance_records
CREATE POLICY "attendance_records_owner_select" ON public.attendance_records
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "attendance_records_owner_insert" ON public.attendance_records
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = auth.uid()
    AND EXISTS (
      SELECT 1 FROM public.attendance_sessions s
      WHERE s.id = session_id AND s.owner_id = auth.uid()
    )
  );

CREATE POLICY "attendance_records_owner_update" ON public.attendance_records
  FOR UPDATE TO authenticated
  USING (owner_id = auth.uid())
  WITH CHECK (owner_id = auth.uid());

CREATE POLICY "attendance_records_owner_delete" ON public.attendance_records
  FOR DELETE TO authenticated
  USING (owner_id = auth.uid());

-- 7. attendance_audit_logs (append-only)
CREATE POLICY "audit_logs_owner_select" ON public.attendance_audit_logs
  FOR SELECT TO authenticated
  USING (owner_id = auth.uid());

CREATE POLICY "audit_logs_owner_insert" ON public.attendance_audit_logs
  FOR INSERT TO authenticated
  WITH CHECK (
    owner_id = auth.uid()
    AND changed_by = auth.uid()
    AND EXISTS (
      SELECT 1 FROM public.classes c
      WHERE c.id = class_id AND c.owner_id = auth.uid()
    )
  );

-- Lưu ý: qr_tokens, attendance_tickets, rate_limit_events cố tình KHÔNG có policy cho anon hoặc authenticated.
-- Chỉ service_role (Edge Functions) được phép truy cập chúng.


-- ============================================================================
-- MIGRATION 003: CÁC HÀM RPC NGUYÊN TỬ (ATOMIC DATABASE FUNCTIONS)
-- Đảm bảo tính nhất quán cao dưới 150+ sinh viên điểm danh đồng thời:
--   - admin_start_or_resume_session: Mở phiên mới hoặc trả lại đúng phiên đang chạy (idempotent)
--   - admin_rotate_qr_token: Cấp token QR mới, dọn token quá hạn, trả sĩ số realtime
--   - admin_extend_session: Gia hạn thêm thời gian an toàn nếu phiên còn đang mở
--   - admin_end_session: Chốt phiên nguyên tử (FOR UPDATE), vô hiệu hóa toàn bộ QR & vé, idempotent
--   - admin_cancel_session: Hủy phiên tạo nhầm, vô hiệu hóa QR & vé
--   - admin_adjust_attendance: Sửa thủ công có mặt/vắng + bắt buộc ghi audit log nguyên tử
--   - public_claim_ticket: Đổi QR token thành vé cá nhân 90 giây (không vô hiệu hóa QR chung)
--   - public_submit_attendance: Xác thực vé + đối chiếu danh sách + ghi nhận nguyên tử (FOR SHARE trên session)
--   - cleanup_expired_ephemeral_data: Dọn dẹp định kỳ token/vé/rate-limit hết hạn
-- ============================================================================

-- Hàm nội bộ sinh mã biên nhận ngắn dễ đọc (không chứa ký tự dễ nhầm O/0/I/1)
CREATE OR REPLACE FUNCTION public._generate_receipt_code()
RETURNS text
LANGUAGE plpgsql
SET search_path = public, extensions
AS $$
DECLARE
  v_chars constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_bytes bytea := gen_random_bytes(6);
  v_out text := 'DD-';
  i int;
BEGIN
  FOR i IN 0..5 LOOP
    v_out := v_out || substr(v_chars, (get_byte(v_bytes, i) % length(v_chars)) + 1, 1);
  END LOOP;
  RETURN v_out;
END;
$$;

-- ============================================================================
-- 1. MỞ HOẶC TIẾP TỤC PHIÊN ĐIỂM DANH (Chỉ gọi từ Edge Function sau khi xác thực admin)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_start_or_resume_session(
  p_owner_id uuid,
  p_class_id uuid,
  p_timeout_minutes integer DEFAULT 30
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_class public.classes%ROWTYPE;
  v_session public.attendance_sessions%ROWTYPE;
  v_timeout integer := GREATEST(5, LEAST(COALESCE(p_timeout_minutes, 30), 180));
  v_vn_date date;
  v_next_number integer;
  v_roster_count integer := 0;
  v_checked_count integer := 0;
  v_reused boolean := false;
BEGIN
  -- Khóa dòng class để chống mở 2 phiên song song khi bấm đúp / mở 2 thiết bị cùng lúc
  SELECT * INTO v_class
  FROM public.classes
  WHERE id = p_class_id
    AND owner_id = p_owner_id
    AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'CLASS_NOT_FOUND', 'message', 'Không tìm thấy lớp học phần.');
  END IF;

  IF v_class.archived_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'CLASS_ARCHIVED', 'message', 'Lớp học phần đã được lưu trữ. Vui lòng khôi phục trước khi điểm danh.');
  END IF;

  -- Chuyển các phiên active đã quá hạn an toàn sang expired_pending (chờ lớp trưởng xác nhận)
  UPDATE public.attendance_sessions
  SET status = 'expired_pending'
  WHERE class_id = p_class_id
    AND status = 'active'
    AND expires_at <= now();

  -- Kiểm tra có phiên đang mở không
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE class_id = p_class_id
    AND status = 'active'
  LIMIT 1;

  IF FOUND THEN
    v_reused := true;
  ELSE
    -- Xác định ngày hiện tại theo múi giờ Việt Nam (Asia/Ho_Chi_Minh)
    v_vn_date := (now() AT TIME ZONE 'Asia/Ho_Chi_Minh')::date;

    -- Tự động tính số thứ tự buổi học (không tính các phiên đã hủy)
    SELECT COALESCE(MAX(session_number), 0) + 1
    INTO v_next_number
    FROM public.attendance_sessions
    WHERE class_id = p_class_id
      AND status != 'cancelled';

    -- Đếm danh sách sinh viên đang hoạt động của lớp
    SELECT COUNT(*)
    INTO v_roster_count
    FROM public.class_members
    WHERE class_id = p_class_id
      AND left_at IS NULL;

    INSERT INTO public.attendance_sessions (
      owner_id,
      class_id,
      session_number,
      session_date,
      status,
      has_roster_snapshot,
      started_at,
      expires_at
    )
    VALUES (
      p_owner_id,
      p_class_id,
      v_next_number,
      v_vn_date,
      'active',
      (v_class.has_official_roster AND v_roster_count > 0),
      now(),
      now() + make_interval(mins => v_timeout)
    )
    RETURNING * INTO v_session;

    -- Chụp nhanh danh sách sinh viên tại thời điểm mở buổi học để bảo toàn lịch sử
    IF v_roster_count > 0 THEN
      INSERT INTO public.session_members (
        owner_id,
        session_id,
        class_member_id,
        student_id,
        order_index,
        student_code,
        last_name,
        first_name
      )
      SELECT
        p_owner_id,
        v_session.id,
        cm.id,
        cm.student_id,
        cm.order_index,
        cm.student_code,
        cm.last_name,
        cm.first_name
      FROM public.class_members cm
      WHERE cm.class_id = p_class_id
        AND cm.left_at IS NULL
      ORDER BY cm.order_index ASC;
    END IF;
  END IF;

  SELECT COUNT(*) INTO v_roster_count
  FROM public.session_members
  WHERE session_id = v_session.id;

  SELECT COUNT(*) INTO v_checked_count
  FROM public.attendance_records
  WHERE session_id = v_session.id
    AND status = 'present';

  RETURN jsonb_build_object(
    'ok', true,
    'reused', v_reused,
    'server_now', now(),
    'session', jsonb_build_object(
      'id', v_session.id,
      'class_id', v_session.class_id,
      'session_number', v_session.session_number,
      'session_date', v_session.session_date,
      'status', v_session.status,
      'has_roster_snapshot', v_session.has_roster_snapshot,
      'started_at', v_session.started_at,
      'expires_at', v_session.expires_at,
      'subject_name', v_class.subject_name,
      'class_code', v_class.class_code,
      'roster_count', v_roster_count,
      'checked_in_count', v_checked_count
    )
  );
END;
$$;

-- ============================================================================
-- 2. XOAY VÒNG TOKEN QR ĐỘNG (Tự dọn token cũ, tránh rác database)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_rotate_qr_token(
  p_owner_id uuid,
  p_session_id uuid,
  p_token_hash text,
  p_ttl_seconds integer DEFAULT 13
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_session public.attendance_sessions%ROWTYPE;
  v_ttl integer := GREATEST(5, LEAST(COALESCE(p_ttl_seconds, 13), 120));
  v_expires_at timestamptz;
  v_checked_count integer := 0;
  v_roster_count integer := 0;
BEGIN
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = p_owner_id
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi điểm danh.');
  END IF;

  IF v_session.status != 'active' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_ACTIVE', 'status', v_session.status, 'message', 'Phiên điểm danh không còn hoạt động.');
  END IF;

  IF v_session.expires_at <= now() THEN
    UPDATE public.attendance_sessions
    SET status = 'expired_pending'
    WHERE id = p_session_id AND status = 'active';
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_EXPIRED', 'status', 'expired_pending', 'message', 'Phiên điểm danh đã quá thời gian an toàn và tạm dừng.');
  END IF;

  -- Dọn các QR token đã hết hạn quá 2 phút của phiên này để tránh phình bảng
  DELETE FROM public.qr_tokens
  WHERE session_id = p_session_id
    AND expires_at < now() - interval '2 minutes';

  v_expires_at := LEAST(now() + make_interval(secs => v_ttl), v_session.expires_at);

  INSERT INTO public.qr_tokens (session_id, token_hash, issued_at, expires_at)
  VALUES (p_session_id, p_token_hash, now(), v_expires_at);

  SELECT COUNT(*) INTO v_checked_count
  FROM public.attendance_records
  WHERE session_id = p_session_id AND status = 'present';

  SELECT COUNT(*) INTO v_roster_count
  FROM public.session_members
  WHERE session_id = p_session_id;

  RETURN jsonb_build_object(
    'ok', true,
    'server_now', now(),
    'token_expires_at', v_expires_at,
    'session_expires_at', v_session.expires_at,
    'checked_in_count', v_checked_count,
    'roster_count', v_roster_count
  );
END;
$$;

-- ============================================================================
-- 3. GIA HẠN PHIÊN ĐANG MỞ (Khi buổi học cần điểm danh thêm thời gian)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_extend_session(
  p_owner_id uuid,
  p_session_id uuid,
  p_extra_minutes integer DEFAULT 15
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_session public.attendance_sessions%ROWTYPE;
  v_extra integer := GREATEST(5, LEAST(COALESCE(p_extra_minutes, 15), 60));
BEGIN
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = p_owner_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi điểm danh.');
  END IF;

  IF v_session.status NOT IN ('active', 'expired_pending') THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_CLOSED', 'message', 'Phiên điểm danh đã đóng.');
  END IF;

  IF v_session.status = 'expired_pending' AND EXISTS (
    SELECT 1 FROM public.attendance_sessions
    WHERE class_id = v_session.class_id AND status = 'active' AND id != v_session.id
  ) THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ANOTHER_ACTIVE_SESSION', 'message', 'Lớp hiện đang có một phiên điểm danh khác đang mở.');
  END IF;

  UPDATE public.attendance_sessions
  SET status = 'active',
      expires_at = GREATEST(now(), expires_at) + make_interval(mins => v_extra)
  WHERE id = p_session_id
  RETURNING * INTO v_session;

  RETURN jsonb_build_object(
    'ok', true,
    'server_now', now(),
    'expires_at', v_session.expires_at,
    'status', v_session.status
  );
END;
$$;

-- ============================================================================
-- 4. KẾT THÚC & CHỐT PHIÊN ĐIỂM DANH (Idempotent, vô hiệu hóa mọi QR & vé)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_end_session(
  p_owner_id uuid,
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_session public.attendance_sessions%ROWTYPE;
  v_present_count integer := 0;
  v_roster_count integer := 0;
  v_absent_count integer := 0;
  v_already_completed boolean := false;
BEGIN
  -- Khóa FOR UPDATE để đảm bảo không có sinh viên nào ghi nhận sau thời điểm kết thúc
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = p_owner_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi điểm danh.');
  END IF;

  IF v_session.status = 'cancelled' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_CANCELLED', 'message', 'Phiên điểm danh này đã bị hủy trước đó.');
  END IF;

  IF v_session.status = 'completed' THEN
    v_already_completed := true;
  ELSE
    UPDATE public.attendance_sessions
    SET status = 'completed',
        ended_at = COALESCE(ended_at, now())
    WHERE id = p_session_id
    RETURNING * INTO v_session;

    -- Vô hiệu hóa ngay lập tức toàn bộ QR token và vé đang lưu hành của phiên này
    UPDATE public.qr_tokens
    SET revoked_at = COALESCE(revoked_at, now())
    WHERE session_id = p_session_id AND revoked_at IS NULL;

    UPDATE public.attendance_tickets
    SET revoked_at = COALESCE(revoked_at, now())
    WHERE session_id = p_session_id AND used_at IS NULL AND revoked_at IS NULL;
  END IF;

  SELECT COUNT(*) INTO v_roster_count
  FROM public.session_members
  WHERE session_id = p_session_id;

  SELECT COUNT(*) INTO v_present_count
  FROM public.attendance_records
  WHERE session_id = p_session_id AND status = 'present';

  IF v_roster_count > 0 THEN
    SELECT COUNT(*) INTO v_absent_count
    FROM public.session_members sm
    WHERE sm.session_id = p_session_id
      AND NOT EXISTS (
        SELECT 1 FROM public.attendance_records ar
        WHERE ar.session_id = p_session_id
          AND ar.normalized_student_code = sm.normalized_student_code
          AND ar.status = 'present'
      );
  ELSE
    v_absent_count := 0;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'already_completed', v_already_completed,
    'server_now', now(),
    'ended_at', v_session.ended_at,
    'roster_count', v_roster_count,
    'present_count', v_present_count,
    'absent_count', v_absent_count
  );
END;
$$;

-- ============================================================================
-- 5. HỦY PHIÊN TẠO NHẦM (Không tính vào số buổi học hoặc số lần vắng)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_cancel_session(
  p_owner_id uuid,
  p_session_id uuid,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_session public.attendance_sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = p_owner_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi điểm danh.');
  END IF;

  IF v_session.status = 'cancelled' THEN
    RETURN jsonb_build_object('ok', true, 'already_cancelled', true);
  END IF;

  UPDATE public.attendance_sessions
  SET status = 'cancelled',
      cancelled_at = now(),
      cancel_reason = NULLIF(BTRIM(COALESCE(p_reason, '')), '')
  WHERE id = p_session_id;

  UPDATE public.qr_tokens
  SET revoked_at = COALESCE(revoked_at, now())
  WHERE session_id = p_session_id AND revoked_at IS NULL;

  UPDATE public.attendance_tickets
  SET revoked_at = COALESCE(revoked_at, now())
  WHERE session_id = p_session_id AND used_at IS NULL AND revoked_at IS NULL;

  RETURN jsonb_build_object('ok', true, 'already_cancelled', false, 'server_now', now());
END;
$$;

-- ============================================================================
-- 6. ĐIỀU CHỈNH THỦ CÔNG CÓ LƯU LỊCH SỬ AUDIT (Gọi từ client authenticated qua RPC)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_adjust_attendance(
  p_session_id uuid,
  p_student_code text,
  p_new_status text,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_owner_id uuid := auth.uid();
  v_session public.attendance_sessions%ROWTYPE;
  v_member public.session_members%ROWTYPE;
  v_record public.attendance_records%ROWTYPE;
  v_norm_code text := public.normalize_student_code(p_student_code);
  v_reason text := BTRIM(COALESCE(p_reason, ''));
  v_prev_status text;
  v_record_id uuid;
  v_full_name text;
  v_display_code text;
BEGIN
  IF v_owner_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNAUTHORIZED', 'message', 'Bạn cần đăng nhập để thực hiện thao tác này.');
  END IF;

  IF p_new_status NOT IN ('present', 'absent') THEN
    RETURN jsonb_build_object('ok', false, 'code', 'INVALID_STATUS', 'message', 'Trạng thái điều chỉnh không hợp lệ.');
  END IF;

  IF char_length(v_reason) < 2 OR char_length(v_reason) > 500 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'INVALID_REASON', 'message', 'Vui lòng nhập lý do điều chỉnh (từ 2 đến 500 ký tự).');
  END IF;

  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = v_owner_id
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi điểm danh.');
  END IF;

  SELECT * INTO v_member
  FROM public.session_members
  WHERE session_id = p_session_id
    AND normalized_student_code = v_norm_code;

  SELECT * INTO v_record
  FROM public.attendance_records
  WHERE session_id = p_session_id
    AND normalized_student_code = v_norm_code
  FOR UPDATE;

  IF NOT FOUND AND v_member.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'STUDENT_NOT_IN_SESSION', 'message', 'Sinh viên không thuộc buổi điểm danh này.');
  END IF;

  v_prev_status := CASE WHEN v_record.id IS NOT NULL THEN v_record.status ELSE 'absent' END;
  v_full_name := COALESCE(v_member.full_name, v_record.submitted_full_name, v_norm_code);
  v_display_code := COALESCE(v_member.student_code, v_record.student_code, p_student_code);

  IF v_prev_status = p_new_status THEN
    RETURN jsonb_build_object('ok', true, 'unchanged', true, 'status', p_new_status);
  END IF;

  IF v_record.id IS NULL THEN
    INSERT INTO public.attendance_records (
      owner_id,
      session_id,
      session_member_id,
      class_member_id,
      student_id,
      student_code,
      submitted_full_name,
      status,
      source,
      is_roster_verified,
      receipt_code,
      checked_in_at,
      original_status,
      original_checked_in_at
    )
    VALUES (
      v_owner_id,
      p_session_id,
      v_member.id,
      v_member.class_member_id,
      v_member.student_id,
      v_display_code,
      v_full_name,
      p_new_status,
      'manual',
      true,
      public._generate_receipt_code(),
      now(),
      'absent',
      NULL
    )
    RETURNING id INTO v_record_id;
  ELSE
    -- Bảo toàn original_status và original_checked_in_at, chỉ cập nhật status hiện tại
    UPDATE public.attendance_records
    SET status = p_new_status,
        checked_in_at = CASE WHEN p_new_status = 'present' AND status = 'absent' THEN now() ELSE checked_in_at END
    WHERE id = v_record.id
    RETURNING id INTO v_record_id;
  END IF;

  INSERT INTO public.attendance_audit_logs (
    owner_id,
    class_id,
    session_id,
    attendance_record_id,
    student_code,
    student_full_name,
    previous_status,
    new_status,
    reason,
    changed_by,
    changed_at
  )
  VALUES (
    v_owner_id,
    v_session.class_id,
    p_session_id,
    v_record_id,
    v_display_code,
    v_full_name,
    v_prev_status,
    p_new_status,
    v_reason,
    v_owner_id,
    now()
  );

  RETURN jsonb_build_object(
    'ok', true,
    'unchanged', false,
    'record_id', v_record_id,
    'previous_status', v_prev_status,
    'new_status', p_new_status,
    'changed_at', now()
  );
END;
$$;

-- ============================================================================
-- 7. SINH VIÊN ĐỔI QR TOKEN THÀNH VÉ CÁ NHÂN 90 GIÂY (Public via Edge Function)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.public_claim_ticket(
  p_token_hash text,
  p_ticket_hash text,
  p_device_hash text DEFAULT NULL,
  p_ip_hash text DEFAULT NULL,
  p_ticket_ttl_seconds integer DEFAULT 90
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_qr public.qr_tokens%ROWTYPE;
  v_session public.attendance_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_ticket_ttl integer := GREATEST(30, LEAST(COALESCE(p_ticket_ttl_seconds, 90), 180));
  v_ticket_expires timestamptz;
  v_ip_hits integer := 0;
  v_dev_hits integer := 0;
  v_existing_device_record public.attendance_records%ROWTYPE;
BEGIN
  -- Dọn rate_limit cũ gọn nhẹ (chỉ xóa khi cần, xác suất thấp hoặc quá 2 phút)
  DELETE FROM public.rate_limit_events
  WHERE created_at < now() - interval '2 minutes';

  -- Giới hạn tần suất hợp lý:
  -- Cho phép tối đa 300 lượt/phút trên 1 IP (phù hợp mạng Wi-Fi trường có 150+ SV cùng quét)
  -- và tối đa 20 lượt/phút trên 1 mã trình duyệt
  IF p_ip_hash IS NOT NULL THEN
    SELECT COUNT(*) INTO v_ip_hits
    FROM public.rate_limit_events
    WHERE bucket_key = 'claim:ip:' || p_ip_hash
      AND created_at > now() - interval '1 minute';

    IF v_ip_hits >= 300 THEN
      RETURN jsonb_build_object('ok', false, 'code', 'RATE_LIMITED', 'message', 'Hệ thống đang có nhiều lượt truy cập cùng lúc. Vui lòng thử lại sau vài giây.');
    END IF;

    INSERT INTO public.rate_limit_events (bucket_key) VALUES ('claim:ip:' || p_ip_hash);
  END IF;

  IF p_device_hash IS NOT NULL THEN
    SELECT COUNT(*) INTO v_dev_hits
    FROM public.rate_limit_events
    WHERE bucket_key = 'claim:dev:' || p_device_hash
      AND created_at > now() - interval '1 minute';

    IF v_dev_hits >= 20 THEN
      RETURN jsonb_build_object('ok', false, 'code', 'RATE_LIMITED', 'message', 'Bạn thao tác quá nhanh. Vui lòng chờ vài giây rồi quét lại.');
    END IF;

    INSERT INTO public.rate_limit_events (bucket_key) VALUES ('claim:dev:' || p_device_hash);
  END IF;

  -- Tìm QR token theo hash
  SELECT * INTO v_qr
  FROM public.qr_tokens
  WHERE token_hash = p_token_hash;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'QR_INVALID', 'message', 'Mã QR không hợp lệ hoặc đã hết hạn. Vui lòng quét mã mới trên màn hình.');
  END IF;

  -- Lấy thông tin phiên học (FOR SHARE cho phép hàng trăm sinh viên quét song song)
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = v_qr.session_id
  FOR SHARE;

  IF NOT FOUND OR v_session.status != 'active' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh đã kết thúc.');
  END IF;

  IF v_session.expires_at <= now() THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh đã kết thúc.');
  END IF;

  IF v_qr.revoked_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh đã kết thúc.');
  END IF;

  IF v_qr.expires_at < now() THEN
    RETURN jsonb_build_object('ok', false, 'code', 'QR_EXPIRED', 'message', 'Mã QR đã hết hạn. Vui lòng quét lại mã QR mới trên màn hình.');
  END IF;

  SELECT * INTO v_class
  FROM public.classes
  WHERE id = v_session.class_id
    AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh không còn khả dụng.');
  END IF;

  -- Kiểm tra nhanh xem trình duyệt này đã điểm danh thành công trong buổi này chưa
  IF p_device_hash IS NOT NULL THEN
    SELECT * INTO v_existing_device_record
    FROM public.attendance_records
    WHERE session_id = v_session.id
      AND device_hash = p_device_hash
      AND status = 'present'
      AND source = 'qr'
    LIMIT 1;

    IF FOUND THEN
      RETURN jsonb_build_object(
        'ok', false,
        'code', 'DEVICE_ALREADY_USED',
        'message', 'Trình duyệt này đã điểm danh trong buổi học hôm nay.'
      );
    END IF;
  END IF;

  -- Cấp vé cá nhân 90 giây (không vượt quá thời điểm hết hạn phiên)
  v_ticket_expires := LEAST(now() + make_interval(secs => v_ticket_ttl), v_session.expires_at);

  INSERT INTO public.attendance_tickets (
    session_id,
    qr_token_id,
    ticket_hash,
    device_hash,
    ip_hash,
    issued_at,
    expires_at
  )
  VALUES (
    v_session.id,
    v_qr.id,
    p_ticket_hash,
    p_device_hash,
    p_ip_hash,
    now(),
    v_ticket_expires
  );

  -- Chỉ trả về thông tin tối thiểu của buổi học, KHÔNG trả danh sách hay dữ liệu sinh viên nào
  RETURN jsonb_build_object(
    'ok', true,
    'server_now', now(),
    'ticket_expires_at', v_ticket_expires,
    'session', jsonb_build_object(
      'subject_name', v_class.subject_name,
      'class_code', v_class.class_code,
      'session_number', v_session.session_number,
      'session_date', v_session.session_date
    )
  );
END;
$$;

-- ============================================================================
-- 8. SINH VIÊN GỬI ĐIỂM DANH NGUYÊN TỬ (Xác thực vé + đối chiếu danh sách + ghi nhận)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.public_submit_attendance(
  p_ticket_hash text,
  p_full_name text,
  p_student_code text,
  p_device_hash text DEFAULT NULL,
  p_ip_hash text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_ticket public.attendance_tickets%ROWTYPE;
  v_session public.attendance_sessions%ROWTYPE;
  v_class public.classes%ROWTYPE;
  v_member public.session_members%ROWTYPE;
  v_existing public.attendance_records%ROWTYPE;
  v_record_id uuid;
  v_receipt text;
  v_checked_at timestamptz;
  v_clean_name text := REGEXP_REPLACE(BTRIM(COALESCE(p_full_name, '')), '\s+', ' ', 'g');
  v_clean_code text := REGEXP_REPLACE(BTRIM(COALESCE(p_student_code, '')), '\s+', '', 'g');
  v_norm_code text := public.normalize_student_code(COALESCE(p_student_code, ''));
  v_norm_name text := public.normalize_vi_name(COALESCE(p_full_name, ''));
  v_canonical_name text;
  v_canonical_code text;
  v_ip_hits integer := 0;
BEGIN
  -- Kiểm tra đầu vào cơ bản ở backend
  IF char_length(v_clean_name) < 2 OR char_length(v_clean_name) > 150 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'INVALID_INPUT', 'message', 'Vui lòng nhập đầy đủ họ và tên hợp lệ.');
  END IF;

  IF char_length(v_clean_code) < 2 OR char_length(v_clean_code) > 64 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'INVALID_INPUT', 'message', 'Vui lòng nhập mã số sinh viên hợp lệ.');
  END IF;

  -- Rate limit nhẹ theo IP (cho phép 350 lượt gửi/phút cho cả lớp dùng chung Wi-Fi)
  IF p_ip_hash IS NOT NULL THEN
    SELECT COUNT(*) INTO v_ip_hits
    FROM public.rate_limit_events
    WHERE bucket_key = 'submit:ip:' || p_ip_hash
      AND created_at > now() - interval '1 minute';

    IF v_ip_hits >= 350 THEN
      RETURN jsonb_build_object('ok', false, 'code', 'RATE_LIMITED', 'message', 'Hệ thống đang xử lý nhiều yêu cầu cùng lúc. Vui lòng bấm gửi lại sau vài giây.');
    END IF;

    INSERT INTO public.rate_limit_events (bucket_key) VALUES ('submit:ip:' || p_ip_hash);
  END IF;

  -- Khóa đúng vé cá nhân này để ngăn double-submit trên cùng 1 vé
  SELECT * INTO v_ticket
  FROM public.attendance_tickets
  WHERE ticket_hash = p_ticket_hash
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TICKET_INVALID', 'message', 'Vé điểm danh không hợp lệ. Vui lòng quét lại mã QR.');
  END IF;

  -- Khóa FOR SHARE trên phiên: 150 sinh viên gửi song song không bị nghẽn,
  -- đồng thời đồng bộ tuyệt đối với admin_end_session (dùng FOR UPDATE)
  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = v_ticket.session_id
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh không tồn tại.');
  END IF;

  SELECT * INTO v_class
  FROM public.classes
  WHERE id = v_session.class_id;

  -- Xử lý idempotency: nếu chính vé này đã ghi nhận thành công cho CÙNG MSSV (do mạng chập chờn gửi lại)
  IF v_ticket.used_at IS NOT NULL THEN
    IF v_ticket.attendance_record_id IS NOT NULL THEN
      SELECT * INTO v_existing
      FROM public.attendance_records
      WHERE id = v_ticket.attendance_record_id;

      IF FOUND AND v_existing.normalized_student_code = v_norm_code THEN
        RETURN jsonb_build_object(
          'ok', true,
          'idempotent', true,
          'receipt', jsonb_build_object(
            'receipt_code', v_existing.receipt_code,
            'full_name', v_existing.submitted_full_name,
            'student_code', v_existing.student_code,
            'subject_name', v_class.subject_name,
            'class_code', v_class.class_code,
            'session_number', v_session.session_number,
            'session_date', v_session.session_date,
            'checked_in_at', v_existing.checked_in_at
          )
        );
      END IF;
    END IF;

    RETURN jsonb_build_object('ok', false, 'code', 'TICKET_USED', 'message', 'Vé điểm danh này đã được sử dụng.');
  END IF;

  -- Nếu lớp trưởng đã kết thúc / hủy phiên, từ chối cả vé chưa hết hạn
  IF v_session.status != 'active' OR v_session.expires_at <= now() OR v_ticket.revoked_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_ENDED', 'message', 'Phiên điểm danh đã kết thúc.');
  END IF;

  -- Kiểm tra hạn vé 90 giây bằng đồng hồ máy chủ
  IF v_ticket.expires_at < now() THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TICKET_EXPIRED', 'message', 'Đã hết thời gian nhập thông tin (90 giây). Vui lòng quét lại mã QR.');
  END IF;

  -- Chống dò danh sách bằng 1 vé hợp lệ (tối đa 5 lần nhập sai thông tin)
  IF v_ticket.failed_attempts >= 5 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TOO_MANY_ATTEMPTS', 'message', 'Bạn đã nhập sai quá số lần cho phép. Vui lòng quét lại mã QR.');
  END IF;

  -- Nếu vé được gắn thiết bị, kiểm tra khớp hoặc dùng thiết bị từ yêu cầu
  IF p_device_hash IS NOT NULL AND v_ticket.device_hash IS NOT NULL AND p_device_hash != v_ticket.device_hash THEN
    RETURN jsonb_build_object('ok', false, 'code', 'TICKET_INVALID', 'message', 'Vé điểm danh không thuộc trình duyệt này. Vui lòng quét lại mã QR.');
  END IF;

  -- Đối chiếu danh sách lớp chính thức (nếu buổi học có danh sách)
  IF v_session.has_roster_snapshot THEN
    SELECT * INTO v_member
    FROM public.session_members
    WHERE session_id = v_session.id
      AND normalized_student_code = v_norm_code;

    IF NOT FOUND OR public.normalize_vi_name(v_member.full_name) != v_norm_name THEN
      -- Ghi tăng số lần nhập sai, TUYỆT ĐỐI KHÔNG tiết lộ họ tên thật hoặc MSSV có tồn tại hay không
      UPDATE public.attendance_tickets
      SET failed_attempts = failed_attempts + 1
      WHERE id = v_ticket.id;

      RETURN jsonb_build_object(
        'ok', false,
        'code', 'INFO_MISMATCH',
        'message', 'Thông tin chưa khớp với danh sách lớp. Vui lòng kiểm tra lại họ tên và MSSV.'
      );
    END IF;

    v_canonical_name := v_member.full_name;
    v_canonical_code := v_member.student_code;
  ELSE
    v_canonical_name := v_clean_name;
    v_canonical_code := v_clean_code;
  END IF;

  -- Kiểm tra MSSV đã có bản ghi trong phiên chưa
  SELECT * INTO v_existing
  FROM public.attendance_records
  WHERE session_id = v_session.id
    AND normalized_student_code = v_norm_code;

  IF FOUND THEN
    IF v_existing.status = 'present' THEN
      RETURN jsonb_build_object(
        'ok', false,
        'code', 'ALREADY_CHECKED_IN',
        'message', 'MSSV này đã được ghi nhận điểm danh trong buổi học hôm nay.'
      );
    ELSE
      RETURN jsonb_build_object(
        'ok', false,
        'code', 'MANUALLY_MARKED_ABSENT',
        'message', 'Trạng thái điểm danh của bạn đã được lớp trưởng điều chỉnh. Vui lòng liên hệ lớp trưởng.'
      );
    END IF;
  END IF;

  -- Kiểm tra trình duyệt đã điểm danh cho sinh viên khác trong phiên chưa
  IF COALESCE(p_device_hash, v_ticket.device_hash) IS NOT NULL THEN
    IF EXISTS (
      SELECT 1 FROM public.attendance_records
      WHERE session_id = v_session.id
        AND device_hash = COALESCE(p_device_hash, v_ticket.device_hash)
        AND status = 'present'
        AND source = 'qr'
        AND normalized_student_code != v_norm_code
    ) THEN
      RETURN jsonb_build_object(
        'ok', false,
        'code', 'DEVICE_ALREADY_USED',
        'message', 'Trình duyệt này đã điểm danh cho một sinh viên khác trong buổi học này.'
      );
    END IF;
  END IF;

  v_receipt := public._generate_receipt_code();
  v_checked_at := now();

  -- Ghi nhận điểm danh nguyên tử (xử lý an toàn tranh chấp đồng thời bằng unique constraint)
  BEGIN
    INSERT INTO public.attendance_records (
      owner_id,
      session_id,
      session_member_id,
      class_member_id,
      student_id,
      student_code,
      submitted_full_name,
      status,
      source,
      is_roster_verified,
      receipt_code,
      ticket_id,
      device_hash,
      checked_in_at,
      original_status,
      original_checked_in_at
    )
    VALUES (
      v_session.owner_id,
      v_session.id,
      v_member.id,
      v_member.class_member_id,
      v_member.student_id,
      v_canonical_code,
      v_canonical_name,
      'present',
      'qr',
      v_session.has_roster_snapshot,
      v_receipt,
      v_ticket.id,
      COALESCE(p_device_hash, v_ticket.device_hash),
      v_checked_at,
      'present',
      v_checked_at
    )
    RETURNING id INTO v_record_id;
  EXCEPTION
    WHEN unique_violation THEN
      -- Kiểm tra nguyên nhân trùng (do MSSV trùng hay do thiết bị trùng)
      IF EXISTS (
        SELECT 1 FROM public.attendance_records
        WHERE session_id = v_session.id
          AND normalized_student_code = v_norm_code
          AND status = 'present'
      ) THEN
        RETURN jsonb_build_object(
          'ok', false,
          'code', 'ALREADY_CHECKED_IN',
          'message', 'MSSV này đã được ghi nhận điểm danh trong buổi học hôm nay.'
        );
      ELSE
        RETURN jsonb_build_object(
          'ok', false,
          'code', 'DEVICE_ALREADY_USED',
          'message', 'Trình duyệt này đã điểm danh cho một sinh viên khác trong buổi học này.'
        );
      END IF;
  END;

  -- Đánh dấu vé đã dùng thành công (chỉ 1 lần duy nhất)
  UPDATE public.attendance_tickets
  SET used_at = v_checked_at,
      attendance_record_id = v_record_id
  WHERE id = v_ticket.id;

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent', false,
    'receipt', jsonb_build_object(
      'receipt_code', v_receipt,
      'full_name', v_canonical_name,
      'student_code', v_canonical_code,
      'subject_name', v_class.subject_name,
      'class_code', v_class.class_code,
      'session_number', v_session.session_number,
      'session_date', v_session.session_date,
      'checked_in_at', v_checked_at
    )
  );
END;
$$;

-- ============================================================================
-- 9. DỌN DẸP DỮ LIỆU TẠM HẾT HẠN (Gọi định kỳ hoặc từ backend)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.cleanup_expired_ephemeral_data()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_qr_deleted integer;
  v_tickets_deleted integer;
  v_rl_deleted integer;
  v_sessions_expired integer;
BEGIN
  UPDATE public.attendance_sessions
  SET status = 'expired_pending'
  WHERE status = 'active'
    AND expires_at <= now();
  GET DIAGNOSTICS v_sessions_expired = ROW_COUNT;

  DELETE FROM public.qr_tokens
  WHERE expires_at < now() - interval '1 hour'
     OR revoked_at < now() - interval '1 hour';
  GET DIAGNOSTICS v_qr_deleted = ROW_COUNT;

  -- Chỉ xóa vé chưa từng gắn với bản ghi điểm danh thành công sau 24 giờ
  DELETE FROM public.attendance_tickets
  WHERE attendance_record_id IS NULL
    AND (expires_at < now() - interval '24 hours' OR revoked_at < now() - interval '24 hours');
  GET DIAGNOSTICS v_tickets_deleted = ROW_COUNT;

  DELETE FROM public.rate_limit_events
  WHERE created_at < now() - interval '10 minutes';
  GET DIAGNOSTICS v_rl_deleted = ROW_COUNT;

  RETURN jsonb_build_object(
    'sessions_expired', v_sessions_expired,
    'qr_deleted', v_qr_deleted,
    'tickets_deleted', v_tickets_deleted,
    'rate_limit_deleted', v_rl_deleted
  );
END;
$$;

-- ============================================================================
-- 10. ĐỐI CHIẾU LẠI CÁC BUỔI ĐÃ CHỐT KHI LỚP MỚI NHẬP DANH SÁCH LẦN ĐẦU
-- Cho phép lớp trưởng đối chiếu buổi đã điểm danh trước khi có danh sách chính thức.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_reconcile_unrostered_session(
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_owner_id uuid := auth.uid();
  v_session public.attendance_sessions%ROWTYPE;
  v_inserted integer := 0;
  v_matched integer := 0;
BEGIN
  IF v_owner_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'code', 'UNAUTHORIZED', 'message', 'Chưa đăng nhập.');
  END IF;

  SELECT * INTO v_session
  FROM public.attendance_sessions
  WHERE id = p_session_id
    AND owner_id = v_owner_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'code', 'SESSION_NOT_FOUND', 'message', 'Không tìm thấy buổi học.');
  END IF;

  IF v_session.has_roster_snapshot THEN
    RETURN jsonb_build_object('ok', false, 'code', 'ALREADY_HAS_ROSTER', 'message', 'Buổi học này đã có danh sách sinh viên.');
  END IF;

  -- Chụp danh sách hiện tại của lớp vào session_members
  INSERT INTO public.session_members (
    owner_id, session_id, class_member_id, student_id, order_index, student_code, last_name, first_name
  )
  SELECT
    v_owner_id, p_session_id, cm.id, cm.student_id, cm.order_index, cm.student_code, cm.last_name, cm.first_name
  FROM public.class_members cm
  WHERE cm.class_id = v_session.class_id
    AND cm.left_at IS NULL
  ON CONFLICT (session_id, normalized_student_code) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  IF v_inserted = 0 THEN
    RETURN jsonb_build_object('ok', false, 'code', 'NO_ROSTER', 'message', 'Lớp vẫn chưa có danh sách sinh viên chính thức.');
  END IF;

  -- Gắn khớp các bản ghi đã điểm danh sẵn với session_members
  UPDATE public.attendance_records ar
  SET session_member_id = sm.id,
      class_member_id = sm.class_member_id,
      student_id = sm.student_id,
      is_roster_verified = true
  FROM public.session_members sm
  WHERE ar.session_id = p_session_id
    AND sm.session_id = p_session_id
    AND ar.normalized_student_code = sm.normalized_student_code;
  GET DIAGNOSTICS v_matched = ROW_COUNT;

  UPDATE public.attendance_sessions
  SET has_roster_snapshot = true
  WHERE id = p_session_id;

  RETURN jsonb_build_object(
    'ok', true,
    'roster_linked', v_inserted,
    'records_matched', v_matched
  );
END;
$$;

-- ============================================================================
-- PHÂN QUYỀN THỰC THI RPC (Nguyên tắc quyền tối thiểu)
-- ============================================================================
REVOKE ALL ON FUNCTION public._generate_receipt_code() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_start_or_resume_session(uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_rotate_qr_token(uuid, uuid, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_extend_session(uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_end_session(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.admin_cancel_session(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_claim_ticket(text, text, text, text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_submit_attendance(text, text, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cleanup_expired_ephemeral_data() FROM PUBLIC, anon, authenticated;

-- Chỉ service_role (Edge Functions) gọi các hàm lõi QR & công khai
GRANT EXECUTE ON FUNCTION public.admin_start_or_resume_session(uuid, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.admin_rotate_qr_token(uuid, uuid, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.admin_extend_session(uuid, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.admin_end_session(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.admin_cancel_session(uuid, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.public_claim_ticket(text, text, text, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.public_submit_attendance(text, text, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.cleanup_expired_ephemeral_data() TO service_role;

-- Admin authenticated được gọi trực tiếp 2 RPC kiểm soát bằng auth.uid()
REVOKE ALL ON FUNCTION public.admin_adjust_attendance(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_adjust_attendance(uuid, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_reconcile_unrostered_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_reconcile_unrostered_session(uuid) TO authenticated;

COMMIT;
