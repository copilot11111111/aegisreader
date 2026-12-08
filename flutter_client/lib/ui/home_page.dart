import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

import '../models/book_item.dart';
import '../models/server_status.dart';
import '../models/device_status.dart';
import '../models/extracted_device.dart';
import '../services/api_service.dart';
import '../services/folder_scanner.dart';
import '../services/ridi_settings_decryptor.dart';
import '../services/zip_service.dart';
import 'theme.dart';
import 'widgets/server_header.dart';
import 'widgets/device_id_card.dart';
import 'widgets/folder_list_view.dart';
import 'widgets/action_bar.dart';
import 'widgets/quest_dialog.dart';
import 'widgets/speed_test_dialog.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final AegisReaderApiService _apiService = AegisReaderApiService();

  // 텍스트 컨트롤러
  late final TextEditingController _serverUrlController;
  late final TextEditingController _deviceIdController;
  late final TextEditingController _folderPathController;
  late final TextEditingController _outputDirController;

  // 서비스별 디바이스 ID 및 상태 개별 저장 (요청 1)
  final Map<String, String> _serviceDeviceIds = {
    'service1': '',
    'service2': '',
    'service3': '',
  };
  final Map<String, DeviceStatus?> _serviceDeviceStatuses = {
    'service1': null,
    'service2': null,
    'service3': null,
  };

  // 상태 플래그
  String _selectedService = 'service1';
  ExtractedDevice? _selectedDevice;
  bool _removeWatermark = false;
  bool _enableSniBypass = true;
  ServerStatus _serverStatus = ServerStatus.offline();
  DeviceStatus? _deviceStatus;
  List<BookItem> _books = [];

  bool _isCheckingServer = false;
  bool _isExtractingDeviceId = false;
  bool _showExtractProgressBar = false;
  double _extractUploadProgress = 0.0;
  String _extractStatusText = '';
  bool _isScanningFolder = false;
  bool _isProcessingBatch = false;
  bool _cancelRequested = false;
  bool _isAladinLoggingIn = false;
  bool _isService3UnsupportedOnMacOs = false;
  String? _service3UnsupportedMessage;

  int _currentBatchIndex = 0;
  int _totalBatchCount = 0;

  // 상단 알림 오버레이 및 디바운스 타이머
  OverlayEntry? _topNotificationEntry;
  Timer? _topNotificationTimer;
  Timer? _deviceIdDebounceTimer;

  // 네트워크 요청 즉시 중단용 토큰
  CancelToken? _currentCancelToken;

  @override
  void initState() {
    super.initState();
    if (Platform.isMacOS && _selectedService == 'service2') {
      _selectedService = 'service1';
    }
    _serverUrlController = TextEditingController(text: 'https://aegisreader.com/api/');
    _deviceIdController = TextEditingController(text: _serviceDeviceIds[_selectedService]);

    // 기본 라이브러리 경로 (리디: library_<UserNo>, 알라딘: Documents 또는 books)
    final defaultLibrary = FolderScanner.getDefaultLibraryPath(_selectedService);
    _folderPathController = TextEditingController(text: defaultLibrary);

    final homeDir = FolderScanner.getHomeDirectory();
    final defaultDownload = p.join(homeDir, 'Downloads');
    _outputDirController = TextEditingController(text: defaultDownload);

    // 초기 서버 연결 점검 및 기본 경로 자동 스캔 시도
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkServerStatus();
      _checkMacOsService3Compatibility();
      if (_folderPathController.text.isNotEmpty && Directory(_folderPathController.text).existsSync()) {
        _scanFolder();
      }
    });
  }

  @override
  void dispose() {
    _dismissTopNotification();
    _deviceIdDebounceTimer?.cancel();
    _serverUrlController.dispose();
    _deviceIdController.dispose();
    _folderPathController.dispose();
    _outputDirController.dispose();
    unawaited(_apiService.dispose());
    super.dispose();
  }

  // 1. 서버 상태 점검
  Future<void> _checkServerStatus() async {
    setState(() => _isCheckingServer = true);
    final status = await _apiService.fetchServerStatus(_serverUrlController.text);
    if (!mounted) return;
    setState(() {
      _serverStatus = status;
      _isCheckingServer = false;
    });

    if (!status.online) {
      _showSnackBar('aegisreader API 서버에 연결할 수 없습니다. 네트워크 연결을 확인하세요.', isError: true);
    }
  }

  void _markMacOsService3Unsupported(String message) {
    FolderScanner.clearAladinAuthSession();
    final wasService3 = _selectedService == 'service3';
    if (wasService3) {
      _serviceDeviceIds['service3'] = _deviceIdController.text;
      _serviceDeviceStatuses['service3'] = _deviceStatus;
    }
    setState(() {
      _isService3UnsupportedOnMacOs = true;
      _service3UnsupportedMessage = message;
      if (wasService3) {
        _selectedService = 'service1';
        _deviceIdController.text = _serviceDeviceIds['service1'] ?? '';
        _deviceStatus = _serviceDeviceStatuses['service1'];
        if (_deviceStatus?.isPremium != true) {
          _removeWatermark = false;
        }
        _folderPathController.text = FolderScanner.getDefaultLibraryPath('service1');
        _books.clear();
        _selectedDevice = null;
      }
    });
    _showTopNotification(message, isError: true);
    if (wasService3 &&
        _folderPathController.text.isNotEmpty &&
        Directory(_folderPathController.text).existsSync()) {
      _scanFolder();
    }
  }

  Future<void> _checkMacOsService3Compatibility() async {
    final result = await FolderScanner.detectMacOsAladinDataProtectionKeychain();
    if (!mounted) return;
    if (result.usesDataProtectionKeychain) {
      _markMacOsService3Unsupported(result.displayMessage);
    }
  }

  // 2. 서비스 변경 핸들러
  void _onServiceChanged(String newService) {
    if (_selectedService == newService) return;
    if (newService == 'service3' && _isService3UnsupportedOnMacOs) {
      _showTopNotification(
        _service3UnsupportedMessage ??
            const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage,
        isError: true,
      );
      return;
    }
    if (!FolderScanner.isServiceSupported(
      newService,
      isMacOsAladinUnsupported: _isService3UnsupportedOnMacOs,
    )) {
      _showTopNotification('예스24(Yes24)는 macOS에서 지원되지 않습니다.', isError: true);
      return;
    }

    // 현재 서비스의 ID 및 상태 저장
    _serviceDeviceIds[_selectedService] = _deviceIdController.text;
    _serviceDeviceStatuses[_selectedService] = _deviceStatus;

    setState(() {
      _selectedService = newService;

      // 대상 서비스의 ID 및 상태 복원
      final restoredId = _serviceDeviceIds[newService] ?? '';
      _deviceIdController.text = restoredId;
      _deviceStatus = _serviceDeviceStatuses[newService];

      // 프리미엄 상태가 아니면 워터마크 제거 비활성화
      if (_deviceStatus?.isPremium != true) {
        _removeWatermark = false;
      }

      // 대상 서비스의 추천 기본 폴더 지정
      _folderPathController.text = FolderScanner.getDefaultLibraryPath(newService);
      _books.clear();
    });

    // 변경된 기본 폴더 자동 스캔 시도
    if (_folderPathController.text.isNotEmpty && Directory(_folderPathController.text).existsSync()) {
      _scanFolder();
    }
  }

  // 2-1. 퀘스트 대상 도서 다이얼로그 표시
  void _showQuestDialog() {
    showDialog(
      context: context,
      builder: (ctx) => QuestDialog(
        deviceStatus: _deviceStatus,
        onFetchQuestBooks: () => _apiService.fetchQuestBooks(_serverUrlController.text),
      ),
    );
  }

  // 2-2. 네트워크 속도 측정 다이얼로그 표시 (20MB/90MB, 분할 전송 모드)
  void _showSpeedTestDialog() {
    showDialog(
      context: context,
      builder: (ctx) => SpeedTestDialog(
        apiService: _apiService,
        serverUrl: _serverUrlController.text,
      ),
    );
  }

  // 3. 디바이스 ID 텍스트 수정 핸들러 (수정 시 워터마크 즉시 소멸 & 700ms 후 자동 쿼터 확인)
  void _onDeviceIdChanged(String newText) {
    final trimmed = newText.trim();
    _serviceDeviceIds[_selectedService] = trimmed;
    _deviceIdDebounceTimer?.cancel();

    if (_deviceStatus != null) {
      setState(() {
        _deviceStatus = null;
        _serviceDeviceStatuses[_selectedService] = null;
        _removeWatermark = false; // 워터마크 체크박스 즉시 소멸
      });
    }

    if (trimmed.isNotEmpty) {
      if (_selectedService == 'service3' && (trimmed.startsWith('TPM1:') || trimmed.startsWith('DP1:'))) {
        FolderScanner.decryptAladinStrings([trimmed]).then((decrypted) {
          if (mounted && decrypted.isNotEmpty && !decrypted.first.startsWith('TPM1:') && !decrypted.first.startsWith('DP1:')) {
            final cleanId = decrypted.first;
            setState(() {
              _deviceIdController.text = cleanId;
              _serviceDeviceIds['service3'] = cleanId;
            });
            _checkDeviceId(silent: true);
          }
        });
        return;
      }

      _deviceIdDebounceTimer = Timer(const Duration(milliseconds: 700), () {
        if (mounted && _deviceIdController.text.trim() == trimmed) {
          _checkDeviceId(silent: true);
        }
      });
    }
  }

  // 4. 디바이스 ID 유효성 및 쿼터 확인
  Future<void> _checkDeviceId({bool silent = false}) async {
    var devId = _deviceIdController.text.trim();
    if (devId.isEmpty) {
      setState(() {
        _deviceStatus = null;
        _serviceDeviceStatuses[_selectedService] = null;
        _removeWatermark = false;
      });
      return;
    }

    if (_selectedService == 'service3' && (devId.startsWith('TPM1:') || devId.startsWith('DP1:'))) {
      try {
        final decrypted = await FolderScanner.decryptAladinStrings([devId]);
        if (decrypted.isNotEmpty && !decrypted.first.startsWith('TPM1:') && !decrypted.first.startsWith('DP1:')) {
          devId = decrypted.first;
          if (mounted) {
            setState(() {
              _deviceIdController.text = devId;
              _serviceDeviceIds['service3'] = devId;
            });
          }
        }
      } catch (_) {}
    }

    try {
      final status = await _apiService.checkDeviceStatus(
        rawUrl: _serverUrlController.text,
        serviceId: _selectedService,
        deviceId: devId,
      );

      if (!mounted) return;
      setState(() {
        _deviceStatus = status;
        _serviceDeviceStatuses[_selectedService] = status;
        if (!status.isPremium) {
          _removeWatermark = false;
        }
      });

      if (!silent) {
        if (status.isPremium) {
          _showTopNotification('프리미엄 인증 성공! 변환 무제한 및 워터마크 제거 활성화');
        } else {
          _showTopNotification('디바이스 ID 확인 완료: 오늘 ${status.quotaUsed} / ${status.dailyQuota}권 변환 (잔여: ${status.remainingQuota}권)');
        }
      }
    } catch (e) {
      if (!mounted) return;
      if (!silent) {
        _showTopNotification('디바이스 ID 확인 실패: $e', isError: true);
      }
    }
  }

  Future<List<ExtractedDevice>> _performDeviceIdExtraction({
    required String filePath,
    String? walFilePath,
    String? shmFilePath,
  }) async {
    if (_selectedService == 'service1') {
      final isDatastore = await RidiSettingsDecryptor.isRidiDatastoreFilePath(filePath);
      final baseLower = p.basename(filePath).toLowerCase();
      if (isDatastore || ((baseLower == 'settings' || baseLower == 'device') && !baseLower.endsWith('.json'))) {
        if (mounted) {
          setState(() {
            _isExtractingDeviceId = true;
            _showExtractProgressBar = false;
            _extractUploadProgress = 0.0;
            _extractStatusText = '';
          });
        }
        try {
          return await RidiSettingsDecryptor.extractDeviceFromSettingsFile(filePath);
        } finally {
          if (mounted) {
            setState(() {
              _isExtractingDeviceId = false;
              _showExtractProgressBar = false;
              _extractUploadProgress = 0.0;
              _extractStatusText = '';
            });
          }
        }
      }
    }

    final file = File(filePath);
    final fileLen = await file.length();
    final isOver1Mb = fileLen > 1024 * 1024;
    final totalMbStr = (fileLen / (1024 * 1024)).toStringAsFixed(1);

    setState(() {
      _isExtractingDeviceId = true;
      _showExtractProgressBar = isOver1Mb;
      _extractUploadProgress = 0.0;
      _extractStatusText = isOver1Mb
          ? '파일 업로드 중... 0.0 / $totalMbStr MB'
          : '';
    });

    if (isOver1Mb) {
      await Future<void>.delayed(Duration.zero);
    }

    int lastReportedPct = -1;
    String lastReportedSentMb = '';

    try {
      return await _apiService.extractDeviceIdFromFile(
        rawUrl: _serverUrlController.text,
        serviceId: _selectedService,
        filePath: filePath,
        walFilePath: walFilePath,
        shmFilePath: shmFilePath,
        onSendProgress: (sent, total) {
          if (!mounted) return;
          final effectiveTotal = total > 0 ? total : fileLen;
          if (!isOver1Mb && effectiveTotal <= 1024 * 1024) return;

          final progress = effectiveTotal > 0
              ? (sent / effectiveTotal).clamp(0.0, 1.0)
              : 0.0;
          final pct = (progress * 100).round();
          final sentMb = (sent / (1024 * 1024)).toStringAsFixed(1);
          final totMb = (effectiveTotal / (1024 * 1024)).toStringAsFixed(1);

          if (sent < effectiveTotal &&
              pct == lastReportedPct &&
              sentMb == lastReportedSentMb) {
            return;
          }
          lastReportedPct = pct;
          lastReportedSentMb = sentMb;

          setState(() {
            _showExtractProgressBar = true;
            _extractUploadProgress = progress;
            if (sent >= effectiveTotal && effectiveTotal > 0) {
              _extractStatusText = '업로드 완료 ($totMb MB) · 서버에서 Device ID 분석 중...';
            } else {
              _extractStatusText = '파일 업로드 중... $sentMb / $totMb MB';
            }
          });
        },
      );
    } finally {
      if (mounted) {
        setState(() {
          _isExtractingDeviceId = false;
          _showExtractProgressBar = false;
          _extractUploadProgress = 0.0;
          _extractStatusText = '';
        });
      }
    }
  }

  // 5. '파일에서 추출' 버튼 핸들러 (대상 서비스 경로 자동 읽기 및 API 요청)
  Future<void> _extractDeviceIdFromFile() async {
    if (!FolderScanner.isServiceSupported(
      _selectedService,
      isMacOsAladinUnsupported: _isService3UnsupportedOnMacOs,
    )) {
      final msg = (_selectedService == 'service3' && _isService3UnsupportedOnMacOs)
          ? (_service3UnsupportedMessage ??
              const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage)
          : '해당 서비스는 현재 운영체제에서 지원되지 않습니다.';
      _showTopNotification(msg, isError: true);
      return;
    }

    final candidatePath = FolderScanner.getDefaultDeviceIdFilePath(
      _selectedService,
      currentLibraryPath: _folderPathController.text.trim(),
    );
    if (candidatePath.isEmpty) {
      _showTopNotification('해당 서비스의 기본 설정 파일 경로를 찾을 수 없습니다.', isError: true);
      return;
    }

    final file = File(candidatePath);

    if (!await file.exists()) {
      _showExtractionFailedDialog(
        candidatePath,
        reason: '지정된 기본 경로에서 설정 파일을 찾을 수 없습니다.',
      );
      return;
    }

    // 알라딘(service3)의 경우 macOS 로컬 sqlite3 CLI로 -wal 병합(TRUNCATE) 선제 시도
    if (_selectedService == 'service3' && Platform.isMacOS) {
      await FolderScanner.checkpointSqliteWal(candidatePath);
    }

    // 파일 접근(읽기) 권한 사전 확인 (macOS App Sandbox 격리 또는 잠금 사전 감지)
    bool isReadable = false;
    try {
      final raf = await file.open(mode: FileMode.read);
      await raf.close();
      isReadable = true;
    } catch (_) {
      isReadable = false;
    }

    if (!isReadable) {
      _showExtractionFailedDialog(
        candidatePath,
        reason: Platform.isMacOS
            ? 'macOS 보안(앱 샌드박스) 정책으로 인해 알라딘 DB 파일에 직접 접근할 수 없습니다.\n'
              '아래 [파일 직접 선택] 또는 [databases 폴더 선택] 버튼을 눌러 지정해주세요.'
            : '설정 파일에 접근할 수 없습니다. 프로그램이 실행 중인지 확인하거나 아래 [파일 직접 선택] 버튼을 이용해주세요.',
      );
      return;
    }

    final defaultGuideReason = _selectedService == 'service1'
        ? '리디 Settings 파일에서 유효한 디바이스 ID를 확인할 수 없습니다.\n'
          '리디북스 PC 앱에 로그인된 상태인지 확인하거나 [파일 직접 선택]으로 scope_v2.json을 선택해주세요.'
        : _selectedService == 'service2'
            ? 'Yes24 Realm 파일에서 유효한 디바이스 ID를 확인할 수 없습니다.\n'
              'Yes24 앱에 로그인한 상태인지 확인하거나 [파일 직접 선택]을 시도해보세요.'
            : '파일 및 -wal 로그 내에서 유효한 디바이스 ID를 확인할 수 없습니다.\n'
              '-wal 로그가 누락되지 않도록 [databases 폴더 선택]을 시도해보세요.';

    try {
      final devices = await _performDeviceIdExtraction(
        filePath: file.path,
      );

      if (!mounted) return;

      _applyExtractedDevices(
        devices,
        targetPath: candidatePath,
        defaultGuideReason: defaultGuideReason,
        successPrefix: '디바이스 ID 자동 추출 성공',
      );
    } on FileSystemException catch (e) {
      if (!mounted) return;
      _showExtractionFailedDialog(
        candidatePath,
        reason: '파일 접근 권한이 제한되었습니다. 아래 버튼을 눌러 파일 또는 폴더를 선택해주세요.\n($e)',
      );
    } catch (e) {
      if (!mounted) return;
      final rawErr = e.toString();
      if (e is DioException) {
        if (e.error is FileSystemException ||
            rawErr.contains('PathAccessException') ||
            rawErr.contains('Operation not permitted')) {
          _showExtractionFailedDialog(
            candidatePath,
            reason: '파일 접근 권한이 제한되었습니다. 아래 버튼을 눌러 파일 또는 폴더를 선택해주세요.',
          );
          return;
        }
      }
      final errorMsg = AegisReaderApiService.resolveDeviceIdErrorReason(
        e,
        defaultGuideReason: defaultGuideReason,
      );
      _showExtractionFailedDialog(candidatePath, reason: errorMsg);
    }
  }

  /// 추출된 디바이스 목록에서 macOS 알라딘 암호화 값(e1:)을 제외하고 UI에 반영합니다.
  void _applyExtractedDevices(
    List<ExtractedDevice> devices, {
    required String targetPath,
    required String defaultGuideReason,
    String successPrefix = '디바이스 ID 추출 성공',
  }) {
    if (Platform.isMacOS &&
        _selectedService == 'service3' &&
        devices.any((d) => AegisReaderApiService.isAladinMacOsEncryptedId(d.deviceId))) {
      _markMacOsService3Unsupported(
        _service3UnsupportedMessage ??
            const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage,
      );
      return;
    }

    if (_selectedService == 'service3' && _books.isNotEmpty) {
      setState(() {
        FolderScanner.matchBooksWithAladinPurchaseList(_books);
      });
    }

    final validDevices = _selectedService == 'service3'
        ? devices.where((d) => !AegisReaderApiService.isAladinMacOsEncryptedId(d.deviceId)).toList()
        : devices;
    final hadOnlyMacEncrypted =
        _selectedService == 'service3' && devices.isNotEmpty && validDevices.isEmpty;

    if (validDevices.isEmpty) {
      final reason = hadOnlyMacEncrypted
          ? '최신 macOS 알라딘 앱은 Device ID가 암호화(e1:)되어 자동 추출할 수 없습니다.\n'
            '${AegisReaderApiService.aladinMacOsKeychainGuide}'
          : defaultGuideReason;
      _showExtractionFailedDialog(targetPath, reason: reason);
      return;
    }

    if (validDevices.length == 1) {
      final extracted = validDevices.first;
      _selectedDevice = extracted;
      final extractedId = extracted.deviceId;
      _deviceIdController.text = extractedId;
      _serviceDeviceIds[_selectedService] = extractedId;
      _showTopNotification('$successPrefix: $extractedId');
      _checkDeviceId(silent: true);
    } else {
      _showSelectDeviceIdDialog(validDevices);
    }
  }

  // 추출 실패 경고 알림창
  void _showExtractionFailedDialog(String targetPath, {String? reason}) {
    final resolvedTargetPath = targetPath.trim().isNotEmpty
        ? targetPath.trim()
        : FolderScanner.getDefaultDeviceIdFilePath(
            _selectedService,
            currentLibraryPath: _folderPathController.text.trim(),
          );
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: AegisReaderTheme.warningColor, size: 22),
            SizedBox(width: 8),
            Text('디바이스 ID 추출 안내', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          ],
        ),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (reason != null && reason.isNotEmpty) ...[
                  Text(reason, style: const TextStyle(fontSize: 13, color: AegisReaderTheme.textPrimary)),
                  const SizedBox(height: 10),
                ],
                const Text(
                  '확인 대상 경로:',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AegisReaderTheme.textMuted),
                ),
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AegisReaderTheme.surfaceBg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: AegisReaderTheme.cardBorder),
                  ),
                  child: SelectableText(
                    resolvedTargetPath,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: AegisReaderTheme.textMuted),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  Platform.isMacOS
                      ? (_selectedService == 'service1'
                          ? '• 리디: ~/Library/Application Support/Ridibooks/datastores/global/Settings\n'
                            '• 키체인(com.ridi.books) 접근 권한이 필요하며, 불가 시 [파일 직접 선택]으로 scope_v2.json을 선택할 수 있습니다.'
                          : '• ${AegisReaderApiService.aladinMacOsKeychainGuide}\n'
                            '• 구버전 알라딘 DB는 NewCrema.sqlite와 -wal 파일에 저장되며 [databases 폴더 선택]을 이용할 수 있습니다.')
                      : '• 리디: %appdata%\\Ridibooks\\datastores\\global\\Settings (또는 sentry\\scope_v2.json)\n'
                        '• 예스24: %appdata%\\Yes24eBook\\.db\\Yes24eBook.realm\n'
                        '• 알라딘: %appdata%\\AladinEbookViewer\\data',
                  style: const TextStyle(fontSize: 11, color: AegisReaderTheme.textMuted, height: 1.4),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('닫기'),
          ),
          if (Platform.isMacOS && _selectedService == 'service3')
            OutlinedButton.icon(
              onPressed: () {
                Navigator.of(ctx).pop();
                _manualPickFolderForDeviceId();
              },
              icon: const Icon(Icons.folder, size: 16),
              label: const Text('databases 폴더 선택'),
            ),
          ElevatedButton.icon(
            onPressed: () {
              Navigator.of(ctx).pop();
              _manualPickFileForDeviceId();
            },
            icon: const Icon(Icons.file_open, size: 16),
            label: const Text('파일 직접 선택'),
          ),
        ],
      ),
    );
  }

  // 보조 1: 사용자가 파일(들)을 직접 선택
  Future<void> _manualPickFileForDeviceId() async {
    String selectedTargetPath = '';
    final defaultGuideReason = _selectedService == 'service1'
        ? '선택한 파일(Settings 또는 scope_v2.json)에서 유효한 디바이스 ID를 확인할 수 없습니다.\n'
          '리디북스 PC 앱에 로그인된 상태인지 확인하거나 다른 파일을 선택해주세요.'
        : _selectedService == 'service2'
            ? '선택한 Realm 파일에서 유효한 디바이스 ID를 찾을 수 없습니다.\n'
              'Yes24 앱에 로그인한 상태인지 확인하거나 올바른 파일을 선택해주세요.'
            : '선택한 파일에서 유효한 디바이스 ID를 찾을 수 없습니다.\n'
              '-wal 파일이 누락되었을 수 있으니 [databases 폴더 선택]을 이용해보세요.';
    try {
      String? initialDir;
      if (Platform.isMacOS && _selectedService == 'service3') {
        final libPath = _folderPathController.text.trim();
        if (libPath.isNotEmpty) {
          final resolved = FolderScanner.resolveEnvironmentPath(libPath);
          final dbDir = p.join(p.dirname(resolved), 'databases');
          if (Directory(dbDir).existsSync()) {
            initialDir = dbDir;
          }
        }
        if (initialDir == null) {
          final defaultDb = FolderScanner.getDefaultDeviceIdFilePath(_selectedService);
          if (defaultDb.isNotEmpty) {
            final parent = p.dirname(defaultDb);
            if (Directory(parent).existsSync()) {
              initialDir = parent;
            }
          }
        }
      }

      final dialogTitle = _selectedService == 'service1'
          ? '리디 설정 파일 선택 (Settings 또는 scope_v2.json)'
          : _selectedService == 'service2'
              ? '예스24 DB 파일 선택 (Yes24eBook.realm)'
              : '디바이스 설정/DB 파일 선택 (NewCrema.sqlite / data 및 -wal)';

      final result = await FilePicker.platform.pickFiles(
        dialogTitle: dialogTitle,
        type: FileType.any,
        initialDirectory: initialDir,
        allowMultiple: true,
      );

      if (result == null || result.files.isEmpty) return;

      String? primaryPath;
      String? walPath;
      String? shmPath;

      for (final f in result.files) {
        final pth = f.path;
        if (pth == null) continue;
        final baseLower = p.basename(pth).toLowerCase();
        if (pth.endsWith('-wal')) {
          walPath = pth;
        } else if (pth.endsWith('-shm')) {
          shmPath = pth;
        } else if (pth.endsWith('.sqlite') ||
            pth.endsWith('data') ||
            pth.endsWith('.json') ||
            pth.endsWith('.realm') ||
            baseLower == 'settings' ||
            baseLower == 'device') {
          primaryPath = pth;
        } else {
          primaryPath ??= pth;
        }
      }

      final filePath = primaryPath ?? result.files.first.path!;
      selectedTargetPath = filePath;

      // 알라딘(service3)의 경우 macOS 로컬 내장 sqlite3 CLI로 -wal 병합(TRUNCATE) 실행 후 API 호출
      if (_selectedService == 'service3' && Platform.isMacOS) {
        await FolderScanner.checkpointSqliteWal(filePath);
      }

      final devices = await _performDeviceIdExtraction(
        filePath: filePath,
        walFilePath: walPath,
        shmFilePath: shmPath,
      );

      if (!mounted) return;

      _applyExtractedDevices(
        devices,
        targetPath: filePath,
        defaultGuideReason: defaultGuideReason,
      );
    } on FileSystemException catch (e) {
      if (!mounted) return;
      _showExtractionFailedDialog(
        selectedTargetPath,
        reason: '파일 접근 권한이 제한되었습니다 ($e).\nmacOS 시스템 설정 > 개인정보 보호 및 보안 > 전체 디스크 접근 권한을 확인해주세요.',
      );
    } catch (e) {
      if (!mounted) return;
      final rawErr = e.toString();
      if (e is DioException) {
        if (e.error is FileSystemException ||
            rawErr.contains('PathAccessException') ||
            rawErr.contains('Operation not permitted')) {
          _showExtractionFailedDialog(
            selectedTargetPath,
            reason: '파일 접근 권한이 제한되었습니다. 다른 위치의 파일을 선택해주세요.',
          );
          return;
        }
      }
      final errorMsg = AegisReaderApiService.resolveDeviceIdErrorReason(
        e,
        defaultGuideReason: defaultGuideReason,
      );
      _showExtractionFailedDialog(selectedTargetPath, reason: errorMsg);
    }
  }

  // 보조 2: macOS 알라딘 databases 폴더 전체를 선택하여 -wal, -shm까지 동시 권한 획득
  Future<void> _manualPickFolderForDeviceId() async {
    String selectedTargetPath = '';
    const defaultGuideReason = '선택한 폴더의 DB 및 -wal 로그에서 유효한 디바이스 ID를 찾을 수 없습니다.';
    try {
      String? initialDir;
      if (Platform.isMacOS && _selectedService == 'service3') {
        final libPath = _folderPathController.text.trim();
        if (libPath.isNotEmpty) {
          final resolved = FolderScanner.resolveEnvironmentPath(libPath);
          final dbDir = p.join(p.dirname(resolved), 'databases');
          if (Directory(dbDir).existsSync()) {
            initialDir = dbDir;
          }
        }
        if (initialDir == null) {
          final defaultDb = FolderScanner.getDefaultDeviceIdFilePath(_selectedService);
          if (defaultDb.isNotEmpty) {
            final parent = p.dirname(defaultDb);
            if (Directory(parent).existsSync()) {
              initialDir = parent;
            }
          }
        }
      }

      final selectedDir = await FilePicker.platform.getDirectoryPath(
        dialogTitle: '알라딘 databases 폴더 선택',
        initialDirectory: initialDir,
      );

      if (selectedDir == null) return;
      selectedTargetPath = selectedDir;

      final sqliteFile = File(p.join(selectedDir, 'NewCrema.sqlite'));
      final dataFile = File(p.join(selectedDir, 'data'));
      final targetFile = sqliteFile.existsSync() ? sqliteFile : (dataFile.existsSync() ? dataFile : null);

      if (targetFile == null) {
        _showExtractionFailedDialog(
          selectedDir,
          reason: '선택한 폴더 안에 NewCrema.sqlite 파일이 존재하지 않습니다.',
        );
        return;
      }

      final filePath = targetFile.path;
      selectedTargetPath = filePath;
      final walFile = File('$filePath-wal');
      final shmFile = File('$filePath-shm');

      // 로컬 체크포인트 시도
      if (Platform.isMacOS) {
        await FolderScanner.checkpointSqliteWal(filePath);
      }

      final devices = await _performDeviceIdExtraction(
        filePath: filePath,
        walFilePath: walFile.existsSync() ? walFile.path : null,
        shmFilePath: shmFile.existsSync() ? shmFile.path : null,
      );

      if (!mounted) return;

      _applyExtractedDevices(
        devices,
        targetPath: filePath,
        defaultGuideReason: defaultGuideReason,
      );
    } catch (e) {
      if (!mounted) return;
      final errorMsg = AegisReaderApiService.resolveDeviceIdErrorReason(
        e,
        defaultGuideReason: defaultGuideReason,
      );
      _showExtractionFailedDialog(selectedTargetPath, reason: errorMsg);
    }
  }

  // 다중 디바이스 ID 선택 다이얼로그 (시인성 높은 V 선택 버튼 적용)
  void _showSelectDeviceIdDialog(List<ExtractedDevice> devices) {
    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.fingerprint, color: AegisReaderTheme.accentColor, size: 24),
            SizedBox(width: 10),
            Text('디바이스 ID 선택', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
          ],
        ),
        content: SizedBox(
          width: 500,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '파일에서 복수의 디바이스 ID가 감지되었습니다.\n사용할 디바이스 ID 항목의 [선택] 버튼을 눌러주세요:',
                  style: TextStyle(fontSize: 12, color: AegisReaderTheme.textMuted, height: 1.4),
                ),
                const SizedBox(height: 14),
                ...devices.map((device) {
                  final id = device.deviceId;
                  final name = device.deviceName.trim();
                  final isAladin = _selectedService == 'service3';
                  // 알라딘이고 디바이스 ID가 여러 개인 경우에만 deviceName 노출 (1개인 경우 미노출)
                  final showDeviceName = isAladin && devices.length > 1 && name.isNotEmpty;
                  final isAladinHwId = id.startsWith('al');
                  return Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: AegisReaderTheme.surfaceBg,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AegisReaderTheme.cardBorder, width: 1.2),
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        _selectedDevice = device;
                        _deviceIdController.text = id;
                        _serviceDeviceIds[_selectedService] = id;
                        if (_selectedService == 'service3' && _books.isNotEmpty) {
                          FolderScanner.matchBooksWithAladinPurchaseList(_books);
                        }
                        Navigator.of(ctx).pop();
                        _showTopNotification(
                          showDeviceName ? '디바이스 ID 선택 완료: $name ($id)' : '디바이스 ID 선택 완료: $id',
                        );
                        _checkDeviceId(silent: true);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: AegisReaderTheme.primary.withOpacity(0.15),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(
                                Icons.vpn_key_rounded,
                                size: 20,
                                color: AegisReaderTheme.accentColor,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    id,
                                    style: const TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                      color: AegisReaderTheme.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      if (showDeviceName)
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: AegisReaderTheme.accentColor.withOpacity(0.18),
                                            borderRadius: BorderRadius.circular(4),
                                            border: Border.all(
                                              color: AegisReaderTheme.accentColor.withOpacity(0.4),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                Icons.devices_rounded,
                                                size: 11,
                                                color: AegisReaderTheme.accentColor,
                                              ),
                                              const SizedBox(width: 4),
                                              Text(
                                                name,
                                                style: const TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.bold,
                                                  color: AegisReaderTheme.accentColor,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: (isAladinHwId
                                                  ? AegisReaderTheme.warningColor
                                                  : AegisReaderTheme.secondaryColor)
                                              .withOpacity(0.15),
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                        child: Text(
                                          isAladinHwId ? '알라딘 전용 하드웨어 ID' : '표준 디바이스 고유 UUID',
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w600,
                                            color: isAladinHwId
                                                ? AegisReaderTheme.warningColor
                                                : AegisReaderTheme.secondaryColor,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 12),
                            // 눈에 잘 띄는 V 선택 버튼
                            ElevatedButton.icon(
                              onPressed: () {
                                _selectedDevice = device;
                                _deviceIdController.text = id;
                                _serviceDeviceIds[_selectedService] = id;
                                if (_selectedService == 'service3' && _books.isNotEmpty) {
                                  FolderScanner.matchBooksWithAladinPurchaseList(_books);
                                }
                                Navigator.of(ctx).pop();
                                _showTopNotification(
                                  showDeviceName ? '디바이스 ID 선택 완료: $name ($id)' : '디바이스 ID 선택 완료: $id',
                                );
                                _checkDeviceId(silent: true);
                              },
                              icon: const Icon(
                                Icons.check_circle_rounded,
                                size: 18,
                                color: Colors.white,
                              ),
                              label: const Text(
                                '선택',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: Colors.white,
                                ),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AegisReaderTheme.primary,
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                elevation: 2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('취소'),
          ),
        ],
      ),
    );
  }

  // 경로 유효성 검사
  String? _getValidDirectory(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;
    final dir = Directory(trimmed);
    if (dir.existsSync()) {
      return dir.path;
    }
    try {
      final parent = dir.parent;
      if (parent.existsSync()) {
        return parent.path;
      }
    } catch (_) {}
    return null;
  }

  // 6. 도서 보관 라이브러리 폴더 찾아보기
  Future<void> _browseLibraryFolder() async {
    try {
      final validDir = _getValidDirectory(_folderPathController.text);
      String? selectedDir;
      try {
        selectedDir = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '도서 보관 라이브러리 폴더 선택',
          initialDirectory: validDir,
        );
      } catch (_) {
        // initialDirectory 실패 시 fallback
        selectedDir = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '도서 보관 라이브러리 폴더 선택',
        );
      }

      if (selectedDir != null) {
        final chosenDir = selectedDir;
        _folderPathController.text = chosenDir;
        _scanFolder();
      }
    } catch (e) {
      _showSnackBar('폴더 선택 창을 열지 못했습니다: $e', isError: true);
    }
  }

  // 7. 복호화 결과 저장 폴더 변경
  Future<void> _browseOutputDir() async {
    try {
      final validDir = _getValidDirectory(_outputDirController.text);
      String? selected;
      try {
        selected = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '복호화 완료 파일 저장 폴더 선택',
          initialDirectory: validDir,
        );
      } catch (_) {
        selected = await FilePicker.platform.getDirectoryPath(
          dialogTitle: '복호화 완료 파일 저장 폴더 선택',
        );
      }

      if (selected != null) {
        final chosen = selected;
        setState(() {
          _outputDirController.text = chosen;
        });
      }
    } catch (e) {
      _showSnackBar('저장 폴더 선택 창을 열지 못했습니다: $e', isError: true);
    }
  }

  // 8. 폴더 목록 불러오기
  Future<void> _scanFolder() async {
    final rawPath = _folderPathController.text.trim();
    if (rawPath.isEmpty) {
      _showSnackBar('스캔할 폴더 경로를 입력해주세요.', isError: true);
      return;
    }

    final resolvedPath = FolderScanner.resolveEnvironmentPath(rawPath);
    if (_selectedService == 'service3' &&
        Platform.isMacOS &&
        FolderScanner.hasMigratedBookWithoutRightsXml(resolvedPath)) {
      _markMacOsService3Unsupported(
        _service3UnsupportedMessage ??
            const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage,
      );
      return;
    }

    setState(() => _isScanningFolder = true);
    try {
      final scanned = await FolderScanner.scanFolder(rawPath, serviceId: _selectedService);
      if (!mounted) return;
      if (_selectedService == 'service3') {
        if (FolderScanner.cachedAladinPurchaseList.isEmpty) {
          await _reloadAladinMetadataIfNeeded(targets: scanned);
        } else {
          FolderScanner.matchBooksWithAladinPurchaseList(scanned);
        }
      }
      setState(() {
        _books = scanned;
        _isScanningFolder = false;
      });
      _showSnackBar('총 ${scanned.length}권의 도서 항목을 불러왔습니다.');
    } catch (e) {
      if (!mounted) return;
      setState(() => _isScanningFolder = false);
      _showSnackBar('폴더 목록 불러오기 실패: $e', isError: true);
    }
  }

  void _resetDefaultLibraryPath() {
    _folderPathController.text = FolderScanner.getDefaultLibraryPath(_selectedService);
    _scanFolder();
  }

  // 9. 체크박스 선택 제어
  void _onSelectAll(bool? val) {
    final targetVal = val ?? false;
    setState(() {
      for (final book in _books) {
        book.isSelected = targetVal;
      }
    });
  }

  void _onItemToggle(BookItem item, bool selected) {
    setState(() {
      item.isSelected = selected;
    });
  }

  // 10. 디렉터리 / 파일 탐색기 열기
  void _openExplorer(BookItem item) {
    final path = item.downloadedFilePath ?? item.path;
    if (Platform.isWindows) {
      Process.run('explorer.exe', ['/select,', path]);
    } else if (Platform.isMacOS) {
      Process.run('open', ['-R', path]);
    } else if (Platform.isLinux) {
      Process.run('xdg-open', [p.dirname(path)]);
    }
  }

  /// 알라딘 도서 메타데이터(downloadKeyEnc 등)가 누락된 경우 data DB 파일을 자동으로 다시 로드하여 보정
  Future<bool> _reloadAladinMetadataIfNeeded({List<BookItem>? targets}) async {
    if (_selectedService != 'service3') return false;

    // 만약 targets가 주어졌고 모든 도서에 downloadKeyEnc가 이미 설정되어 있다면 생략
    if (targets != null &&
        targets.isNotEmpty &&
        targets.every((b) => b.downloadKeyEnc != null && b.downloadKeyEnc!.isNotEmpty)) {
      return true;
    }

    // 만약 이미 캐시가 존재한다면 매칭만 먼저 시도
    if (FolderScanner.cachedAladinPurchaseList.isNotEmpty) {
      if (targets != null) {
        FolderScanner.matchBooksWithAladinPurchaseList(targets);
      }
      FolderScanner.matchBooksWithAladinPurchaseList(_books);
      if (targets == null ||
          targets.every((b) => b.downloadKeyEnc != null && b.downloadKeyEnc!.isNotEmpty)) {
        if (mounted) setState(() {});
        return true;
      }
    }

    // data DB 파일 경로 탐색
    String? dataFilePath;
    if (targets != null) {
      for (final b in targets) {
        if (b.metaFilePath != null && File(b.metaFilePath!).existsSync()) {
          dataFilePath = b.metaFilePath;
          break;
        }
      }
    }
    if (dataFilePath == null || dataFilePath.isEmpty) {
      for (final b in _books) {
        if (b.metaFilePath != null && File(b.metaFilePath!).existsSync()) {
          dataFilePath = b.metaFilePath;
          break;
        }
      }
    }
    dataFilePath ??= FolderScanner.getDefaultDeviceIdFilePath(
      'service3',
      currentLibraryPath: _folderPathController.text.trim(),
    );

    if (dataFilePath.isEmpty || !File(dataFilePath).existsSync()) {
      return false;
    }

    try {
      // ignore: avoid_print
      final devices = await _apiService.extractDeviceIdFromFile(
        rawUrl: _serverUrlController.text.trim(),
        serviceId: 'service3',
        filePath: dataFilePath,
      );

      if (Platform.isMacOS &&
          devices.any((d) => AegisReaderApiService.isAladinMacOsEncryptedId(d.deviceId))) {
        if (mounted) {
          _markMacOsService3Unsupported(
            _service3UnsupportedMessage ??
                const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage,
          );
        }
        return false;
      }

      // 디바이스 ID 입력창이 비어있다면 추출된 디바이스 ID 자동 반영 (macOS는 i-OS/Mac 기기 우선, e1: 암호화 값 제외)
      final usableDevices = devices
          .where((d) => !AegisReaderApiService.isAladinMacOsEncryptedId(d.deviceId))
          .toList();
      if (_deviceIdController.text.trim().isEmpty && usableDevices.isNotEmpty) {
        final ExtractedDevice preferred;
        if (Platform.isMacOS || Platform.isIOS) {
          preferred = usableDevices.firstWhere(
            (d) =>
                d.deviceType == 'i-OS' ||
                d.deviceName.toLowerCase().contains('mac') ||
                d.deviceName.toLowerCase().contains('ipad') ||
                d.deviceName.toLowerCase().contains('iphone') ||
                d.deviceName.toLowerCase().contains('ios') ||
                RegExp(r'^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$').hasMatch(d.deviceId),
            orElse: () => usableDevices.firstWhere(
              (d) => d.deviceType == 'PC_Aladin' || d.deviceName.toLowerCase().contains('pc'),
              orElse: () => usableDevices.first,
            ),
          );
        } else {
          preferred = usableDevices.firstWhere(
            (d) => d.deviceType == 'PC_Aladin' || d.deviceName.toLowerCase().contains('pc'),
            orElse: () => usableDevices.firstWhere(
              (d) => d.deviceType == 'i-OS' || d.deviceName.toLowerCase().contains('mac'),
              orElse: () => usableDevices.first,
            ),
          );
        }
        _deviceIdController.text = preferred.deviceId;
        _selectedDevice = preferred;
      }

      // 갱신된 캐시로 도서 목록 재매칭
      if (targets != null) {
        FolderScanner.matchBooksWithAladinPurchaseList(targets);
      }
      FolderScanner.matchBooksWithAladinPurchaseList(_books);

      if (mounted) setState(() {});
      // ignore: avoid_print
      return true;
    } catch (e) {
      // ignore: avoid_print
      return false;
    }
  }

  void _handleAladinLogout() {
    FolderScanner.clearAladinAuthSession();
    setState(() {});
    _showSnackBar('알라딘 로그인이 해제되었습니다.');
  }

  Future<bool> _showAladinLoginDialog() async {
    final deviceId = _deviceIdController.text.trim();
    if (deviceId.isEmpty) {
      _showSnackBar('먼저 키체인 접근 앱에서 확인한 Device ID를 입력한 뒤 알라딘 로그인을 진행해주세요.', isError: true);
      return false;
    }

    final initialUserId = FolderScanner.aladinAuthUserId ??
        FolderScanner.cachedAladinUser?['userId']?.toString().trim() ??
        '';
    final userIdCtrl = TextEditingController(text: initialUserId);
    final pwCtrl = TextEditingController();
    bool submitting = false;
    bool obscurePw = true;
    String? errorText;

    try {
      final loggedIn = await showDialog<bool>(
        context: context,
        barrierDismissible: !submitting,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) {
            Future<void> submit() async {
              if (submitting) return;
              final uid = userIdCtrl.text.trim();
              final pw = pwCtrl.text;
              if (uid.isEmpty || pw.isEmpty) {
                setDialogState(() {
                  errorText = '알라딘 아이디와 비밀번호를 모두 입력해주세요.';
                });
                return;
              }
              setDialogState(() {
                submitting = true;
                errorText = null;
              });
              if (mounted) {
                setState(() => _isAladinLoggingIn = true);
              }
              try {
                final res = await _apiService.loginAladin(
                  userId: uid,
                  password: pw,
                  deviceId: deviceId,
                  deviceName: _selectedDevice?.deviceName,
                  deviceType: _selectedDevice?.deviceType,
                );
                if (mounted) {
                  setState(() {
                    _selectedDevice = res.matchedDevice ?? _selectedDevice;
                    _isAladinLoggingIn = false;
                  });
                  _showTopNotification('알라딘 로그인 성공 (${res.userId})');
                }
                if (ctx.mounted) {
                  Navigator.of(ctx).pop(true);
                }
              } catch (e) {
                final msg = e.toString().replaceFirst('Exception: ', '');
                if (mounted) {
                  setState(() => _isAladinLoggingIn = false);
                }
                if (ctx.mounted) {
                  setDialogState(() {
                    submitting = false;
                    errorText = msg;
                  });
                }
              }
            }

            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.login, color: AegisReaderTheme.secondaryColor, size: 20),
                  SizedBox(width: 8),
                  Text('알라딘 계정 로그인', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                ],
              ),
              content: SizedBox(
                width: 400,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      '최신 macOS 알라딘 앱 도서는 라이선스 발급을 위해 알라딘 로그인이 필요합니다.',
                      style: TextStyle(fontSize: 12, color: AegisReaderTheme.textMuted),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: userIdCtrl,
                      enabled: !submitting,
                      autofocus: initialUserId.isEmpty,
                      decoration: const InputDecoration(
                        labelText: '알라딘 아이디',
                        isDense: true,
                      ),
                      textInputAction: TextInputAction.next,
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: pwCtrl,
                      enabled: !submitting,
                      autofocus: initialUserId.isNotEmpty,
                      obscureText: obscurePw,
                      onSubmitted: (_) => submit(),
                      decoration: InputDecoration(
                        labelText: '비밀번호',
                        isDense: true,
                        suffixIcon: IconButton(
                          icon: Icon(obscurePw ? Icons.visibility_off : Icons.visibility, size: 18),
                          onPressed: () => setDialogState(() => obscurePw = !obscurePw),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '아이디와 비밀번호는 알라딘 서버로만 직접 전송되며 기기나 변환 서버에 저장되지 않습니다.',
                      style: TextStyle(fontSize: 11, color: AegisReaderTheme.textMuted),
                    ),
                    if (errorText != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        errorText!,
                        style: const TextStyle(fontSize: 12, color: AegisReaderTheme.errorColor),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: submitting ? null : () => Navigator.of(ctx).pop(false),
                  child: const Text('취소'),
                ),
                ElevatedButton(
                  onPressed: submitting ? null : submit,
                  child: submitting
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('로그인'),
                ),
              ],
            );
          },
        ),
      );
      return loggedIn == true;
    } finally {
      if (mounted && _isAladinLoggingIn) {
        setState(() => _isAladinLoggingIn = false);
      }
      userIdCtrl.dispose();
      pwCtrl.dispose();
    }
  }

  // 11. 업로드 실행 - 선택 항목 업로드
  Future<void> _uploadSelected() async {
    final selectedBooks = _books.where((b) => b.isSelected).toList();
    if (selectedBooks.isEmpty) {
      _showSnackBar('업로드할 도서를 선택해주세요.', isError: true);
      return;
    }
    await _reloadAladinMetadataIfNeeded(targets: selectedBooks);
    _runBatch(selectedBooks);
  }

  // 12. 업로드 실행 - 전체 항목 업로드
  Future<void> _uploadAll() async {
    if (_books.isEmpty) {
      _showSnackBar('불러온 도서 목록이 없습니다.', isError: true);
      return;
    }
    await _reloadAladinMetadataIfNeeded(targets: _books);
    _runBatch(_books);
  }

  // 일괄 업로드 파이프라인
  Future<void> _runBatch(List<BookItem> targets) async {
    if (_selectedService == 'service3' && _isService3UnsupportedOnMacOs) {
      _showTopNotification(
        _service3UnsupportedMessage ??
            const MacOsAladinSupportResult(usesDataProtectionKeychain: true).displayMessage,
        isError: true,
      );
      return;
    }

    // 알라딘의 경우 downloadKeyEnc가 없는 항목이 있다면 data 파일 리로드 시도
    await _reloadAladinMetadataIfNeeded(targets: targets);

    final deviceId = _deviceIdController.text.trim();
    if (deviceId.isEmpty) {
      _showSnackBar('디바이스 ID를 먼저 입력하거나 우측 [파일에서 추출]을 눌러주세요.', isError: true);
      return;
    }

    if (Platform.isMacOS && _selectedService == 'service3') {
      final needsLogin = targets.any((b) => !b.isDirectory || !FolderScanner.hasAladinRightsXml(b.path));
      if (needsLogin && !FolderScanner.hasAladinAuthToken) {
        final loggedIn = await _showAladinLoginDialog();
        if (!loggedIn || !FolderScanner.hasAladinAuthToken) {
          return;
        }
      }
    }

    final outDir = Directory(_outputDirController.text.trim());
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }

    setState(() {
      _isProcessingBatch = true;
      _cancelRequested = false;
      _currentBatchIndex = 0;
      _totalBatchCount = targets.length;
    });

    int successCount = 0;
    int failedCount = 0;

    for (int i = 0; i < targets.length; i++) {
      if (_cancelRequested) break;

      final book = targets[i];
      File? tempZipFile;

      try {
        _currentCancelToken = CancelToken();

        // 단계 1: 폴더인 경우 ZIP 압축
        String uploadFilePath = book.path;
        if (book.isDirectory) {
          setState(() {
            book.status = BookStatus.zipping;
            book.statusMessage = '폴더 패키징 중...';
            book.progress = 0.0;
          });

          final tempZipPath = p.join(
            Directory.systemTemp.path,
            '${p.basename(book.path)}.zip',
          );
          tempZipFile = File(tempZipPath);

          await AegisReaderZipService.createZipFromDirectory(
            Directory(book.path),
            tempZipFile,
            isCancelled: () => _cancelRequested,
            onProgress: (current, total) {
              if (mounted) {
                setState(() {
                  book.progress = total > 0 ? current / total : 0.0;
                  book.statusMessage = '압축 중 ($current / $total)';
                });
              }
            },
          );
          uploadFilePath = tempZipPath;
        }

        if (_cancelRequested) break;

        // 메타데이터 파일 확인 및 자동 보정
        String? metaPath = book.metaFilePath;
        if (metaPath == null || !File(metaPath).existsSync()) {
          if (_selectedService == 'service1') {
            metaPath = FolderScanner.findRidiMetaFile(book.path, userNo: book.userNo, bookNo: book.bookNo);
          } else if (_selectedService == 'service2') {
            metaPath = FolderScanner.getDefaultDeviceIdFilePath('service2');
          } else if (_selectedService == 'service3') {
            metaPath = FolderScanner.getDefaultDeviceIdFilePath('service3', currentLibraryPath: _folderPathController.text.trim());
          }
        }

        // service3인 경우 메타데이터 제출은 선택 옵션
        if (_selectedService != 'service3' && (metaPath == null || !File(metaPath).existsSync())) {
          setState(() {
            book.status = BookStatus.failed;
            book.statusMessage = '메타데이터 누락';
            book.errorMessage = '도서 메타데이터 파일을 찾을 수 없습니다.';
          });
          failedCount++;
          continue;
        }

        if (metaPath != null && !File(metaPath).existsSync()) {
          metaPath = null;
        }

        // 알라딘의 경우 downloadKeyEnc가 여전히 누락되어 있다면 캐시에서 최후 매칭 시도
        if (_selectedService == 'service3' && (book.downloadKeyEnc == null || book.downloadKeyEnc!.isEmpty)) {
          final cleanItemId = book.bookNo ?? p.basename(book.path).replaceAll(RegExp(r'\.(epub_comic|epub|zip|cpub)$', caseSensitive: false), '');
          final cachedItem = FolderScanner.cachedAladinPurchaseList.firstWhere(
            (b) => b['itemId']?.toString().trim() == cleanItemId,
            orElse: () => <String, dynamic>{},
          );
          if (cachedItem.isNotEmpty) {
            book.downloadKeyEnc = cachedItem['downloadKeyEnc']?.toString();
            book.downloadKeyId ??= cachedItem['downloadKeyId']?.toString();
            if (cachedItem['title'] != null && cachedItem['title'].toString().isNotEmpty) {
              book.detectedTitle = cachedItem['title'].toString();
            }
          }
        }

        // 단계 2: 서버로 업로드 및 복호화 요청
        setState(() {
          book.status = BookStatus.uploading;
          book.statusMessage = '복호화 요청 전송 중...';
          book.progress = 0.0;
        });

        final requireLicenseOnMacOs =
            Platform.isMacOS &&
            _selectedService == 'service3' &&
            (!book.isDirectory || !FolderScanner.hasAladinRightsXml(book.path));

        final results = await _apiService.decryptBook(
          rawUrl: _serverUrlController.text,
          serviceId: _selectedService,
          deviceId: deviceId,
          filePath: uploadFilePath,
          datFilePath: book.datFilePath,
          metaFilePath: metaPath,
          clientBookPath: book.clientBookPath ?? book.path,
          bookNo: book.bookNo,
          userNo: book.userNo,
          downloadKeyEnc: book.downloadKeyEnc,
          downloadKeyId: book.downloadKeyId,
          selectedDevice: _selectedDevice,
          clientType: 'flutter_client',
          removeWatermark: _removeWatermark,
          parallel: true,
          requireLicenseOnMacOs: requireLicenseOnMacOs,
          cancelToken: _currentCancelToken,
          onStatusUpdate: (msg) {
            if (mounted) {
              setState(() {
                book.statusMessage = msg;
              });
            }
          },
          onSendProgress: (sent, total) {
            if (mounted && total > 0) {
              setState(() {
                book.progress = (sent / total).clamp(0.0, 1.0);
              });
            }
          },
        );

        if (_cancelRequested) break;

        // 단계 3: 복호화된 결과 파일 다운로드
        if (results.isEmpty) {
          throw Exception('서버에서 복호화 결과를 반환하지 않았습니다.');
        }

        setState(() {
          book.status = BookStatus.downloading;
          book.statusMessage = '복호화 결과 다운로드 중...';
          book.progress = 0.0;
        });

        String? finalSavedPath;
        String? savedFileName;
        for (final res in results) {
          if (_cancelRequested) break;
          final cleanFileName = res.downloadFileName.replaceAll(RegExp(r'[\\/*?:"<>|\x00-\x1f]'), '_').trim();
          final effectiveFileName = cleanFileName.isNotEmpty ? cleanFileName : res.downloadFileName;
          final targetSavePath = p.join(outDir.path, effectiveFileName);
          await _apiService.downloadFile(
            rawUrl: _serverUrlController.text,
            token: res.token,
            savePath: targetSavePath,
            fileSize: res.sizeBytes,
            parallel: true,
            cancelToken: _currentCancelToken,
            onReceiveProgress: (rec, total) {
              if (mounted && total > 0) {
                setState(() {
                  book.progress = rec / total;
                  book.statusMessage =
                      '분할 다운로드 중 ${(rec / (1024 * 1024)).toStringAsFixed(1)} / ${(total / (1024 * 1024)).toStringAsFixed(1)} MB';
                });
              }
            },
          );
          finalSavedPath = targetSavePath;
          savedFileName = res.downloadFileName;
        }

        if (_cancelRequested) break;

        // 성공 마킹 및 도서명/저장파일명 업데이트
        setState(() {
          book.status = BookStatus.success;
          book.statusMessage = '완료';
          book.progress = 1.0;
          book.downloadedFilePath = finalSavedPath;
          if (savedFileName != null) {
            book.savedFileName = savedFileName;
            book.detectedTitle = p.basenameWithoutExtension(savedFileName);
          }
        });
        successCount++;

        // 도서 1권 복호화 완료 즉시 일일 쿼터 실시간 갱신 (silent)
        if (deviceId.isNotEmpty) {
          await _checkDeviceId(silent: true);
        }
      } catch (e) {
        final isCancel = _cancelRequested ||
            (e is DioException && CancelToken.isCancel(e)) ||
            e.toString().contains('중단되었습니다');
        if (isCancel) {
          setState(() {
            book.status = BookStatus.idle;
            book.statusMessage = '중단됨';
            book.errorMessage = '사용자에 의해 작업이 중단되었습니다.';
          });
          break;
        }
        setState(() {
          book.status = BookStatus.failed;
          book.statusMessage = '실패';
          book.errorMessage = AegisReaderApiService.extractDioErrorMessage(
            e,
            fallback: '복호화에 실패했습니다.',
          );
        });
        failedCount++;
      } finally {
        _currentCancelToken = null;
        if (tempZipFile != null && await tempZipFile.exists()) {
          try {
            await tempZipFile.delete();
          } catch (_) {}
        }
      }

      setState(() {
        _currentBatchIndex = i + 1;
      });
    }

    setState(() {
      _isProcessingBatch = false;
      _currentCancelToken = null;
    });

    if (_cancelRequested) {
      _showTopNotification('업로드 작업이 중단되었습니다.');
    } else {
      // 최종 쿼터 정보 갱신
      if (deviceId.isNotEmpty) {
        await _checkDeviceId(silent: true);
      }
      _showTopNotification('작업 완료: 성공 $successCount권, 실패 $failedCount권');
    }
  }

  void _cancelBatch() {
    setState(() {
      _cancelRequested = true;
    });
    if (_currentCancelToken != null && !_currentCancelToken!.isCancelled) {
      _currentCancelToken!.cancel('사용자에 의해 작업이 중단되었습니다.');
    }
  }

  // 상단 알림 오버레이 닫기
  void _dismissTopNotification() {
    _topNotificationTimer?.cancel();
    _topNotificationTimer = null;
    if (_topNotificationEntry != null) {
      try {
        _topNotificationEntry?.remove();
      } catch (_) {}
      _topNotificationEntry = null;
    }
  }

  // 상단 알림 배너 표시
  void _showTopNotification(String message, {bool isError = false}) {
    if (!mounted) return;

    _dismissTopNotification();

    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (ctx) => Positioned(
        top: 20,
        left: 24,
        right: 24,
        child: Align(
          alignment: Alignment.topCenter,
          child: Material(
            color: Colors.transparent,
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0.0, end: 1.0),
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutBack,
              builder: (ctx, animVal, childWidget) {
                return Transform.translate(
                  offset: Offset(0, -18 * (1 - animVal)),
                  child: Opacity(
                    opacity: animVal.clamp(0.0, 1.0),
                    child: childWidget,
                  ),
                );
              },
              child: Container(
                constraints: const BoxConstraints(maxWidth: 620),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: isError ? const Color(0xFF991B1B) : const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isError ? const Color(0xFFEF4444) : AegisReaderTheme.accentColor,
                    width: 1.2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.45),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isError ? Icons.error_outline_rounded : Icons.check_circle_rounded,
                      color: isError ? const Color(0xFFFCA5A5) : AegisReaderTheme.accentColor,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        message,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    InkWell(
                      onTap: _dismissTopNotification,
                      borderRadius: BorderRadius.circular(12),
                      child: const Padding(
                        padding: EdgeInsets.all(3.0),
                        child: Icon(Icons.close, size: 16, color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    overlay.insert(entry);
    _topNotificationEntry = entry;

    _topNotificationTimer = Timer(const Duration(milliseconds: 3800), () {
      if (_topNotificationEntry == entry) {
        _dismissTopNotification();
      }
    });
  }

  void _showSnackBar(String message, {bool isError = false}) {
    _showTopNotification(message, isError: isError);
  }

  @override
  Widget build(BuildContext context) {
    final selectedBooksCount = _books.where((b) => b.isSelected).length;
    final isPrem = _deviceStatus?.isPremium ?? false;

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final targetWidth = max(constraints.maxWidth, 820.0);
            final targetHeight = max(constraints.maxHeight, 650.0);

            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              child: SingleChildScrollView(
                scrollDirection: Axis.vertical,
                physics: const ClampingScrollPhysics(),
                child: SizedBox(
                  width: targetWidth,
                  height: targetHeight,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 8.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // 1. 최상단: 서버 URL, 서비스 탭, 워터마크 토글 (URL, 새로고침, 온라인 배지 우측 고정)
                        ServerHeader(
                          serverUrlController: _serverUrlController,
                          serverStatus: _serverStatus,
                          isCheckingServer: _isCheckingServer,
                          selectedService: _selectedService,
                          isPremium: isPrem,
                          removeWatermark: _removeWatermark,
                          onCheckServer: _checkServerStatus,
                          onServiceChanged: _onServiceChanged,
                          onToggleWatermark: (val) => setState(() => _removeWatermark = val),
                          onOpenQuest: _showQuestDialog,
                          onOpenSpeedTest: _showSpeedTestDialog,
                          enableSniBypass: _enableSniBypass,
                          onToggleSniBypass: (val) {
                            setState(() => _enableSniBypass = val);
                            _apiService.setSniBypassEnabled(val);
                          },
                          service3Disabled: _isService3UnsupportedOnMacOs,
                          service3DisabledReason: '미지원 버전',
                          service3DisabledMessage: _service3UnsupportedMessage,
                        ),

                        if (_selectedService == 'service3') ...[
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                            decoration: BoxDecoration(
                              color: Colors.amber.withOpacity(0.12),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.amber.withOpacity(0.35)),
                            ),
                            child: const Row(
                              children: [
                                Icon(Icons.info_outline, color: Colors.amberAccent, size: 16),
                                SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '2026.11 이상 버전인 경우 PowerShell에서 관리자 권한을 물어보면 모두 허용해주세요.',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.amberAccent,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],

                        const SizedBox(height: 6),

                        // 2. 디바이스 ID 입력 및 파일 추출 카드 (가로 전체 확장)
                        DeviceIdCard(
                          controller: _deviceIdController,
                          serviceId: _selectedService,
                          deviceStatus: _deviceStatus,
                          isExtracting: _isExtractingDeviceId,
                          showProgressBar: _showExtractProgressBar,
                          uploadProgress: _extractUploadProgress,
                          uploadStatusText: _extractStatusText,
                          onExtractFromFile: _extractDeviceIdFromFile,
                          onManualFilePick: _manualPickFileForDeviceId,
                          onChanged: _onDeviceIdChanged,
                          onSubmitted: (_) => _checkDeviceId(),
                          isAladinLoggedIn: FolderScanner.hasAladinAuthToken,
                          aladinLoginUserId: FolderScanner.aladinAuthUserId,
                          isAladinLoggingIn: _isAladinLoggingIn,
                          onAladinLogin: _showAladinLoginDialog,
                          onAladinLogout: _handleAladinLogout,
                        ),

                        const SizedBox(height: 6),

                        // 3. 도서 라이브러리 폴더 스캔 및 목록 뷰 (중간 전체를 채우고 창 높이에 따라 유연하게 확장)
                        Expanded(
                          child: FolderListView(
                            pathController: _folderPathController,
                            books: _books,
                            isScanning: _isScanningFolder,
                            isBusy: _isProcessingBatch,
                            selectedService: _selectedService,
                            onBrowseFolder: _browseLibraryFolder,
                            onScanFolder: _scanFolder,
                            onUseDefaultPath: _resetDefaultLibraryPath,
                            onSelectAll: _onSelectAll,
                            onItemToggle: _onItemToggle,
                            onOpenDirectory: _openExplorer,
                          ),
                        ),

                        const SizedBox(height: 6),

                        // 4. 하단 액션 바 (창 크기와 무관하게 항상 최하단에 완벽 고정)
                        ActionBarWidget(
                          outputDirController: _outputDirController,
                          totalCount: _books.length,
                          selectedCount: selectedBooksCount,
                          isBusy: _isProcessingBatch,
                          currentProcessingIndex: _currentBatchIndex,
                          totalProcessingCount: _totalBatchCount,
                          onBrowseOutputDir: _browseOutputDir,
                          onUploadSelected: _uploadSelected,
                          onUploadAll: _uploadAll,
                          onCancel: _cancelBatch,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
