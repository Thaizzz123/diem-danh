// ============================================================================
// CẤU HÌNH KẾT NỐI SUPABASE (CHỈ CẦN ĐIỀN ĐÚNG 2 DÒNG BÊN DƯỚI)
// Mở file này bằng Notepad (hoặc sửa trực tiếp trên GitHub sau khi up lên).
//
// LƯU Ý BẢO MẬT:
// - CHỈ điền Project URL và Publishable Key (dạng sb_publishable_... hoặc anon key).
// - TUYỆT ĐỐI KHÔNG dán Secret key (sb_secret_...) hoặc service_role key vào đây!
// ============================================================================
window.__DIEM_DANH_CONFIG__ = {
  // 1. Dán Project URL tại: Supabase > Project Settings > API > Project URL
  supabaseUrl: '',

  // 2. Dán Publishable key tại: Supabase > Project Settings > API Keys > Publishable key
  supabasePublishableKey: '',

  // Chu kỳ đổi mã QR động (giây, mặc định 10)
  qrRotationSeconds: 10,

  // Thời hạn an toàn tối đa 1 phiên điểm danh nếu quên tắt (phút, mặc định 30)
  sessionTimeoutMinutes: 30,

  // Tên website
  appName: 'Điểm danh',
};
