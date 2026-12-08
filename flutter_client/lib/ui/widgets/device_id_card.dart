import 'dart:io';
import 'package:flutter/material.dart';
import '../../models/device_status.dart';
import '../../services/api_service.dart';
import '../theme.dart';

class DeviceIdCard extends StatelessWidget {
  final TextEditingController controller;
  final String serviceId;
  final DeviceStatus? deviceStatus;
  final bool isExtracting;
  final bool showProgressBar;
  final double uploadProgress;
  final String? uploadStatusText;
  final VoidCallback onExtractFromFile; // 요청: 대상 서비스 경로 자동 읽기 및 API 요청
  final VoidCallback? onManualFilePick;  // 보조: 다른 파일 수동 선택
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool? isMacOsOverride;
  final bool isAladinLoggedIn;
  final String? aladinLoginUserId;
  final bool isAladinLoggingIn;
  final VoidCallback? onAladinLogin;
  final VoidCallback? onAladinLogout;

  const DeviceIdCard({
    super.key,
    required this.controller,
    required this.serviceId,
    required this.deviceStatus,
    required this.isExtracting,
    this.showProgressBar = false,
    this.uploadProgress = 0.0,
    this.uploadStatusText,
    required this.onExtractFromFile,
    this.onManualFilePick,
    this.onChanged,
    this.onSubmitted,
    this.isMacOsOverride,
    this.isAladinLoggedIn = false,
    this.aladinLoginUserId,
    this.isAladinLoggingIn = false,
    this.onAladinLogin,
    this.onAladinLogout,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AegisReaderTheme.cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AegisReaderTheme.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.vpn_key_rounded, color: AegisReaderTheme.accentColor, size: 18),
              const SizedBox(width: 8),
              const Text(
                'Device ID',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: AegisReaderTheme.textPrimary,
                ),
              ),
              const Spacer(),
              if (onManualFilePick != null)
                TextButton.icon(
                  onPressed: isExtracting ? null : onManualFilePick,
                  icon: const Icon(Icons.file_open_outlined, size: 13, color: AegisReaderTheme.textMuted),
                  label: const Text(
                    '다른 파일 직접 선택',
                    style: TextStyle(fontSize: 11, color: AegisReaderTheme.textMuted),
                  ),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted,
                  decoration: InputDecoration(
                    hintText: 'Device ID를 직접 입력하거나 우측 [파일에서 추출] 버튼을 누르세요',
                    prefixIcon: const Icon(Icons.fingerprint, color: AegisReaderTheme.textMuted, size: 18),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    isDense: true,
                    suffixIcon: controller.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 15),
                            onPressed: () {
                              controller.clear();
                              onChanged?.call('');
                            },
                          )
                        : null,
                  ),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              // '파일에서 추출' 버튼 (자동 추출 및 검증)
              OutlinedButton.icon(
                onPressed: isExtracting ? null : onExtractFromFile,
                icon: isExtracting
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: AegisReaderTheme.accentColor),
                      )
                    : const Icon(Icons.auto_awesome, size: 15, color: AegisReaderTheme.secondaryColor),
                label: const Text('파일에서 추출', style: TextStyle(fontSize: 12)),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  foregroundColor: AegisReaderTheme.secondaryColor,
                  side: const BorderSide(color: AegisReaderTheme.secondaryColor, width: 1.2),
                ),
              ),
            ],
          ),
          if (isExtracting && showProgressBar) ...[
            const SizedBox(height: 8),
            _buildUploadProgressBar(),
          ],
          if (deviceStatus != null) ...[
            const SizedBox(height: 8),
            _buildStatusResult(context, deviceStatus!),
          ],
          if ((isMacOsOverride ?? Platform.isMacOS) && serviceId == 'service3') ...[
            const SizedBox(height: 8),
            _buildMacOsKeychainGuideBanner(),
          ],
        ],
      ),
    );
  }

  Widget _buildMacOsKeychainGuideBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: Colors.amber.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Icons.vpn_key_outlined, size: 15, color: Colors.amber.shade300),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  AegisReaderApiService.aladinMacOsKeychainGuide,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Colors.amber.shade200,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
          if (onAladinLogin != null) ...[
            const SizedBox(height: 6),
            const Divider(height: 1, color: Color(0x33F59E0B)),
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(
                  isAladinLoggedIn ? Icons.verified_user_outlined : Icons.login,
                  size: 14,
                  color: isAladinLoggedIn ? AegisReaderTheme.successColor : Colors.amber.shade300,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    isAladinLoggedIn
                        ? '알라딘 로그인됨${(aladinLoginUserId != null && aladinLoginUserId!.isNotEmpty) ? ' ($aladinLoginUserId)' : ''}'
                        : '최신 macOS 알라딘 도서 복호화를 위해 로그인이 필요합니다.',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: isAladinLoggedIn ? AegisReaderTheme.successColor : Colors.amber.shade200,
                    ),
                  ),
                ),
                if (isAladinLoggedIn) ...[
                  TextButton(
                    onPressed: isAladinLoggingIn ? null : onAladinLogin,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: Colors.amber.shade200,
                    ),
                    child: const Text('재로그인', style: TextStyle(fontSize: 11)),
                  ),
                  if (onAladinLogout != null)
                    TextButton(
                      onPressed: isAladinLoggingIn ? null : onAladinLogout,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        foregroundColor: AegisReaderTheme.textMuted,
                      ),
                      child: const Text('로그아웃', style: TextStyle(fontSize: 11)),
                    ),
                ] else
                  OutlinedButton(
                    onPressed: isAladinLoggingIn ? null : onAladinLogin,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: Colors.amber.shade200,
                      side: BorderSide(color: Colors.amber.withValues(alpha: 0.55)),
                    ),
                    child: isAladinLoggingIn
                        ? const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
                        : const Text('알라딘 로그인', style: TextStyle(fontSize: 11.5)),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildUploadProgressBar() {
    final clamped = uploadProgress.clamp(0.0, 1.0);
    final pct = (clamped * 100).round();
    final isAnalyzing = clamped >= 1.0;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: AegisReaderTheme.surfaceBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: AegisReaderTheme.secondaryColor.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                isAnalyzing ? Icons.analytics_outlined : Icons.cloud_upload_rounded,
                size: 14,
                color: AegisReaderTheme.secondaryColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  (uploadStatusText != null && uploadStatusText!.isNotEmpty)
                      ? uploadStatusText!
                      : '파일 업로드 중... ($pct%)',
                  style: const TextStyle(
                    fontSize: 11,
                    color: AegisReaderTheme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '$pct%',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  color: AegisReaderTheme.secondaryColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: isAnalyzing ? null : clamped,
              backgroundColor: AegisReaderTheme.cardBg,
              color: AegisReaderTheme.secondaryColor,
              minHeight: 5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusResult(BuildContext context, DeviceStatus status) {
    final isPremium = status.isPremium;
    final remaining = status.remainingQuota;
    final totalDaily = status.dailyQuota;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: isPremium
            ? AegisReaderTheme.accentColor.withOpacity(0.08)
            : AegisReaderTheme.secondaryColor.withOpacity(0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: isPremium
              ? AegisReaderTheme.accentColor.withOpacity(0.3)
              : AegisReaderTheme.secondaryColor.withOpacity(0.3),
        ),
      ),
      child: Row(
        children: [
          Icon(
            isPremium ? Icons.workspace_premium : Icons.account_circle,
            color: isPremium ? AegisReaderTheme.accentColor : AegisReaderTheme.secondaryColor,
            size: 18,
          ),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: isPremium ? AegisReaderTheme.accentColor : AegisReaderTheme.secondaryColor,
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text(
              isPremium ? 'PREMIUM' : 'STANDARD',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 9,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              isPremium
                  ? (status.expiresAt != null
                      ? '프리미엄 활성 (만료: ${status.expiresAt!.toLocal().toString().split(' ')[0]}) - 변환 무제한 / 워터마크 제거 가능'
                      : '프리미엄 활성 - 변환 무제한 / 워터마크 제거 가능')
                  : '작업 제한: 1시간당 ${status.quotaUsed} / $totalDaily 권 변환 (잔여: $remaining권)',
              style: const TextStyle(fontSize: 11, color: AegisReaderTheme.textPrimary),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!isPremium && remaining <= 5)
            Text(
              '잔여량 부족',
              style: TextStyle(
                fontSize: 10,
                color: remaining == 0 ? AegisReaderTheme.errorColor : AegisReaderTheme.warningColor,
                fontWeight: FontWeight.bold,
              ),
            ),
        ],
      ),
    );
  }
}
