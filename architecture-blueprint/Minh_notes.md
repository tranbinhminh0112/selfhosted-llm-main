INFERENCE FLOW
- Reverse proxy và giới hạn kết nối: 
•	Xử lý HTTPS và chứng chỉ TLS (Transport Layer Security certificate).
•	Giới hạn đầu vào như số kết nối, kích thước request và các đường dẫn được phép.
•	Chuyển tiếp hai chiều: đưa request vào gateway và trả kết quả về client, kể cả khi streaming.
- Gateway kiểm tra request:
•	Gateway xác minh API key, kiểm tra bạn có quyền dùng lab-30b
•	áp dụng giới hạn context, output và số request đồng thời
•	Nếu route bật DLP (Data Loss Prevention), gateway dùng DLP để tìm thông tin nhạy cảm như mật khẩu, API key hoặc số CCCD trong prompt trước khi gửi lên GPU
- LiteLLM → Worker. 
LiteLLM Router chọn worker để gửi từng request. Nếu lab-chat có 3 worker đang sẵn sàng, router chọn một worker cho mỗi request theo cấu hình cân tải. Nếu chỉ có 1 worker như phiên lab đầu, mọi request hợp lệ đều đi tới worker đó.
Ba phần điều phối ở ba cấp:
•	LiteLLM Router chọn request đi tới worker nào.
•	Fleet controller quyết định khi nào cấp thêm hoặc thu hồi worker.
•	vLLM xếp lịch và gom các request mà một worker đã nhận để chạy hiệu quả trên GPU.
- Worker ingress:
•	Kiểm tra quyền dispatch nghĩa là worker xác minh gateway có được phép giao request cụ thể này cho nó chạy hay không. 
- vLLM trên GPU:
Là engine đã nạp model. Nó xử lý prompt, có thể gộp nhiều request để dùng GPU hiệu quả, rồi sinh token và gửi kết quả trở lại gateway. 
- Kiểm soát output tại gateway: 
Áp dụng chính sách đầu ra. Nếu cho phép streaming, gateway phát từng phần theo chính sách của route. Nếu cần kiểm tra toàn bộ, gateway giữ kết quả đến khi model sinh xong và kiểm tra đạt.
- Result
Là kết quả client nhận được. Gateway trả qua reverse proxy trên chính kết nối HTTP ban đầu. Với streaming, kết nối đó mở trong lúc câu trả lời được gửi dần.

CONTROL FLOW
- Admin: Là bạn, người vận hành hệ thống. Bạn chọn model 30B, cấu hình GPU và thời hạn 5 giờ, rồi gửi yêu cầu bật phiên.
- Control API: Nhận yêu cầu quản trị, kiểm tra quyền của bạn và tra cấu hình model đã được duyệt. Sau đó nó ghi vào PostgreSQL trạng thái mong muốn, ví dụ phiên này cần một worker 30B.
- Fleet controller: So sánh trạng thái mong muốn với thực tế. Ví dụ, hệ thống cần một worker nhưng hiện có 0. Controller kiểm tra ngân sách và thời hạn rồi yêu cầu cấp máy. Nó cũng theo dõi việc khởi động và điều phối thu hồi cuối phiên.
•	Fleet controller → Worker ingress: chuẩn bị và quản lý worker. Khi bật phiên, Fleet gọi Runpod để tạo Pod và khởi động worker. Khi kết thúc phiên, Fleet yêu cầu worker drain, tức là ngừng nhận request mới và xử lý nốt việc đang chạy theo deadline.
•	Worker ingress là lớp phần mềm ở cửa vào của máy ảo hoặc Pod GPU. Nó nhận request từ LiteLLM, kiểm tra quyền và trạng thái worker, rồi chuyển request cho vLLM.
•	Fleet controller → Worker Registry: Fleet cập nhật thông tin đã xác minh về worker, gồm địa chỉ, model đang chạy và trạng thái như loading, ready hoặc draining. LiteLLM đọc Registry để biết có thể gửi request tới worker nào.
- Redis giữ bộ đếm, slot và trạng thái hàng đợi tạm thời để các gateway phối hợp giới hạn request inference.

