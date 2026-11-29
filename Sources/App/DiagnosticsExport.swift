//
//  DiagnosticsExport.swift
//  EquilController
//
//  诊断日志导出：把「这台手机 + 这次连接」的全部事实打包成一个 txt，
//  用系统分享面板发出去（微信/AirDrop/邮件都行）。
//
//  为什么必须给用户这个按钮：连接问题时，界面上的几行状态永远不够。
//  真实排查需要的东西是——
//    1. 版本号 / iOS 版本 / 机型（决定走哪条代码分支）
//    2. 这台泵暴露了哪些 GATT 服务与特征（决定 F000/F001 还是 FFE0/FFE1）
//    3. 命中的是哪条通道
//    4. BLE 每次读写的原始 HEX 与时间顺序（决定协议对不对）
// 这些东西现在都散在 logLines 里，用户没法一键发出来。
//

import Foundation
import SwiftUI
import UIKit

enum Diagnostics {

    /// 生成诊断报告纯文本。不发任何网络请求，不离开设备。
    @MainActor
    static func report(model: EquilControllerModel) -> String {
        let now = DateFormatter()
        now.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let stamp = now.string(from: Date())

        var out: [String] = []
        out.append("=== 科研泵3.1 诊断报告 ===")
        out.append("生成时间: \(stamp)")
        out.append("App 版本: \(AppVersion.text)")
        out.append("系统: iOS \(UIDevice.current.systemVersion)  机型: \(UIDevice.current.model)")
        out.append("Bundle: \(Bundle.main.bundleIdentifier ?? "-")")
        out.append("")

        out.append("--- 状态 ---")
        out.append("序列号(SN): \(model.serialNumber.isEmpty ? "(未读到)" : model.serialNumber)")
        out.append("已配对: \(model.isPaired ? "是" : "否")")
        out.append("设备标识(脱敏): \(mask(model.pairedDevice))")
        out.append("运行模式: \(model.runMode.displayName)")
        out.append("电池: \(model.batteryPercent.map { "\($0)%" } ?? "-")")
        out.append("余量: \(model.reservoirUnits.map { "\($0) U" } ?? "-")")
        out.append("状态行: \(model.statusLine)")
        out.append("")

        out.append("--- GATT ---")
        out.append("命中通道: \(model.channelLabel)")
        out.append("泵暴露的服务: \(model.gattServiceList.isEmpty ? "(还没连过)" : model.gattServiceList.joined(separator: ", "))")
        out.append("该服务下的特征: \(model.gattCharList.isEmpty ? "(还没连过)" : model.gattCharList.joined(separator: ", "))")
        out.append("")

        out.append("--- BLE 日志（\(model.logLines.count) 行）---")
        out.append(contentsOf: model.logLines)
        out.append("")
        out.append("=== 报告结束 ===")
        return out.joined(separator: "\n")
    }

    /// 把报告写到临时目录，返回文件 URL（分享面板用 URL 才会保留 .txt 原名）。
    @MainActor
    static func writeToTemporaryFile(model: EquilControllerModel) -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let name = "科研泵3.1-诊断-\(f.string(from: Date())).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let text = report(model: model)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// 只留前 6 位 + 后 4 位，中间打码。配对密钥不进日志。
    private static func mask(_ s: String) -> String {
        guard s.count > 10 else { return s.isEmpty ? "-" : "***" }
        return "\(s.prefix(6))…\(s.suffix(4))"
    }
}

/// UIActivityViewController 的 SwiftUI 包装（iOS 15 可用，ShareLink 要 16）。
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
