//
//  PackageBannerView+Actions.swift
//  Irisin
//
//  Created by Lakr Aream on 2021/8/20.
//  Copyright © 2021 Lakr Aream. All rights reserved.
//

import AptRepository
import UIKit

extension PackageBannerView {
    /// The install button's menu, rebuilt from the package's eligible
    /// actions every time it opens. The navigation bar and a long press on a
    /// cell show the same one.
    var actionMenu: UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                guard let self, let host = parentViewController else { return completion([]) }
                var actions = PackageMenu.menuElements(for: package, from: host)
                if opensQueue, let queue = InterfaceHostController.enclosing(host)?.queuePage,
                   queue.canExecuteQueued(from: host), let plan = PackageQueue.shared.plan
                {
                    let revision = PackageQueue.shared.revision
                    actions.append(UIAction(
                        title: String(localized: "Execute Queue"),
                        image: UIImage(systemName: "play.fill")
                    ) { [weak host, weak queue] _ in
                        guard let host, let queue, PackageQueue.shared.plan?.id == plan.id,
                              PackageQueue.shared.revision == revision
                        else { return }
                        queue.executeQueued(from: host)
                    })
                }
                completion(actions)
            },
        ])
    }

    /// A tap queues the quick action, or opens the queue the package is
    /// already in; a long press opens the menu. A package built for
    /// another bootstrap only explains itself. The title
    /// dims the moment the tap lands and comes back once the action has run.
    @objc
    func performQuickAction() {
        // the page, taken now: the banner may leave it while the action runs
        guard let host = parentViewController else { return }
        guard package.isSupportedOnDevice else {
            PackageMenu.presentUnsupportedArchitecture(of: package, from: host)
            return
        }
        guard let action = obtainQuickAction() else {
            if opensQueue {
                InterfaceHostController.enclosing(host)?.openQueue()
            }
            return
        }
        button.titleLabel?.alpha = 0.5
        Task {
            await action.block(package, host, PopoverAnchor(button))
            button.titleLabel?.alpha = 1
        }
    }

    /// The package is queued as it is: the tap goes to the queue, and the
    /// menu, with Remove from Queue, is a long press away.
    var opensQueue: Bool {
        PackageQueue.shared.isQueued(package.identity) && obtainQuickAction() == nil
    }

    /// What a tap does: the first eligible action for a file or a package
    /// that is not installed, Update or Downgrade for one that is and shows a
    /// different version, Replace for a different queued package record. nil
    /// when the tap opens the menu instead, or the queue for a package
    /// queued as it is (`opensQueue`).
    func obtainQuickAction() -> PackageMenu.Item? {
        let actions = PackageMenu.eligibleActions(for: package)
        guard !PackageQueue.shared.isQueued(package.identity) else {
            return actions.first { $0.descriptor == .replace }
        }
        guard package.localFileURL == nil,
              PackageCenter.default.obtainPackageInstallationInfo(with: package.identity) != nil
        else { return actions.first }
        return actions.first { $0.descriptor == .update || $0.descriptor == .downgrade }
    }
}
