import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:saber/data/drive/drive_device_check.dart';

class DriveDevicePanel extends StatelessWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    icon: const Icon(Icons.network_check),
    label: const Text('检查设备和 Drive 网络'),
    onPressed: () {
      final result = DriveDeviceCheck.run();
      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('设备和网络检查'),
            scrollable: true,
            content: FutureBuilder(
              future: result,
              builder: (context, snapshot) {
                if (snapshot.hasError) return const Text('未能完成检查，请稍后重试。');
                final check = snapshot.data;
                if (check == null)
                  return const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('正在连接 Google 的公开接口，不会读取帐号或笔记。'),
                      SizedBox(height: 12),
                      LinearProgressIndicator(),
                    ],
                  );
                final services = switch (check.services) {
                  .enabled => '已安装并启用',
                  .disabled => '已停用，Google 登录可能不可用',
                  .missing => '未检测到，Google 登录可能不可用',
                  .unknown => '无法读取',
                };
                final endpoint = switch (check.endpoint) {
                  .reachable => '可访问',
                  .unexpected => '响应异常，请检查网络登录页或代理',
                  .unreachable => '连接失败，请检查设备网络',
                };
                String status(bool? on, String yes, String no) => on == null
                    ? '无法读取'
                    : on
                    ? yes
                    : no;
                return SizedBox(
                  width: 390,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final (label, value) in [
                        if (check.api != null) ('Android API', '${check.api}'),
                        ('Google Play 服务', services),
                        ('Drive 公开接口', endpoint),
                        ('应用后台限制', status(check.restricted, '已限制', '系统未报告限制')),
                        ('省电模式', status(check.powerSaver, '已开启', '已关闭')),
                        ('电池优化', status(check.powerExempt, '已豁免', '按系统策略管理')),
                      ])
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: Text(label)),
                              Expanded(
                                child: Text(value, textAlign: TextAlign.end),
                              ),
                            ],
                          ),
                        ),
                      const Divider(height: 22),
                      const Text(
                        '此检查不读取账号或笔记，也不会更改系统设置。'
                        '登录与文件传输请用测试样本验证。ColorOS 仍可能限制后台运行。',
                      ),
                    ],
                  ),
                );
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
        ),
      );
    },
  );
}
