//
//  QueueChangeController.swift
//  Irisin
//
//  Created by Lakr Aream on 2026/9/17.
//  Copyright © 2026 Lakr Aream. All rights reserved.
//

import AptRepository
import AptResolver
import Combine
import IrisinProtocol
import SPIndicator
import UIKit

/// What a tap does to the queue, as a diff, before it does it. Every request
/// comes up here, the first one too, and so does a package leaving the
/// queue: a section per kind of change, what was asked for ahead of the
/// dependencies it brings, each row a `QueueChange` with its version at the
/// trailing edge. A removal that leaves dependencies nobody needs lists them
/// below as boxes to tick, none ticked. The sheet solves on its own, again
/// on every tick and whenever the queue or the packages move, and Confirm
/// takes exactly what it shows; when that is nothing, Open Queue takes its
/// place. While the repositories refresh the sheet keeps the catalogue it
/// was solved with, and Confirm holds the answer against the one there is:
/// a package no longer offered as it was asks to check again, in an alert
/// the user may cancel. A request the solver refuses shows none of
/// this: `PackageDiagnosticController` is the sheet, with Close in place of
/// a way back. A refusal that comes later, from a tick or a queue that
/// moved, is pushed over the last answer, which is still there to go back to.
/// Update All that held updates back for packages only another repository
/// than their own offers names them under Needs Another Repository, each
/// with the move, and Migrate and Update pushes the update with them moved.
final class QueueChangeController: UIViewController, UITableViewDelegate {
    enum Request {
        case actions([ResolutionAction])
        case updateAll
        /// Update All with the packages that need another repository moved
        /// there (`PackageQueue.Migration`).
        case migrate
        /// The package leaves the queue, with whatever it came with.
        case withdraw(String)
    }

    nonisolated enum Section: Hashable {
        case changes(QueueChange.Kind, dependencies: Bool)
        case cleanup, dropped
        /// Update All's packages that need another repository, and the
        /// row that moves them.
        case migration
        /// The footer that closes the sheet. The text is the identity, so a
        /// new text is a new section and the table asks for it again.
        case note(String)
        case queueOnly
    }

    nonisolated enum Row: Hashable {
        case change(QueueChange)
        case dropped(QueueChange)
        /// An unneeded package; its box follows `ticked`.
        case cleanup(String)
        case unchanged
        /// A package Update All needs from another repository.
        case move(QueueChange)
        /// Migrate and Update.
        case migrate
        case queueOnly
    }

    private let request: Request
    private let shortcut: QueueConfirmation.Shortcut?
    private weak var source: UIViewController?
    private var proposal: PackageQueue.Proposal?
    private var failure: ResolutionFailure?
    /// The unneeded packages the user ticked; nil until the first answer,
    /// which starts from the queue's own.
    private var ticked: Set<String>?
    /// The last plan's unneeded list, kept while the next one is solved so
    /// the rows stay where they are.
    private var unneeded: [String: [String]] = [:]
    /// What Update All offers to move, while the sheet shows Update All.
    private var migration: PackageQueue.Migration?
    /// The packages this sheet's plan moves to another repository: a
    /// change row says so.
    private var moves: [String: (package: Package, origin: URL)] = [:]
    private var work: Task<Void, Never>?
    /// Confirm was tapped and the answer is being held against the
    /// packages as they are now.
    private var confirming: Task<Void, Never>?
    private var shortcutRender: UUID?
    private var displayedShortcutPlan: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private lazy var icons = PackageIconCache { [weak self] in self?.redraw() }

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private lazy var confirmButton = UIBarButtonItem(
        primaryAction: UIAction(title: String(localized: "Confirm")) { [weak self] _ in self?.commit() }
    )
    private lazy var shortcutButton = UIBarButtonItem(
        primaryAction: UIAction(title: shortcut?.title ?? String(localized: "Confirm")) { [weak self] _ in
            guard let self, let displayedShortcutPlan else { return }
            commit(.execute(displayedShortcutPlan))
        }
    )
    /// Stands in for Confirm when the request leaves the queue as it is:
    /// there is nothing to confirm, and the queue is where the user was going.
    private lazy var openQueueButton = UIBarButtonItem(
        primaryAction: UIAction(title: String(localized: "Open Queue")) { [weak self] _ in
            guard let self else { return }
            InterfaceHostController.enclosing(self)?.openQueue()
        }
    )
    private let spinner = UIActivityIndicatorView(style: .medium)

    private lazy var dataSource: EditableTableDiffableDataSource<Section, Row> = .init(
        tableView: tableView
    ) { [unowned self] table, indexPath, row in
        let cell = table.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        cell.contentConfiguration = content(for: row)
        cell.selectionStyle = switch row {
        case let .cleanup(name): blockers(of: name).isEmpty ? .default : .none
        case .migrate, .queueOnly: .default
        default: .none
        }
        // a cleanup row's tick is an icon in its own content and nothing
        // else says it: the trait carries it, and a blocked row says that
        // it cannot be ticked at all
        cell.accessibilityTraits = switch row {
        case let .cleanup(name) where !blockers(of: name).isEmpty: .notEnabled
        case let .cleanup(name): (ticked ?? []).contains(name) ? [.button, .selected] : .button
        case .migrate, .queueOnly: .button
        default: .staticText
        }
        cell.accessoryView = versionLabel(for: row, reusing: cell.accessoryView as? UILabel)
        return cell
    }

    /// Set around a withdrawal swipe. A change to just that package can
    /// be queued without a sheet (`takeIfPlain`).
    @TaskLocal static var takesPlainChanges = false

    /// A scoped observer at the presentation boundary; normal UI uses `show` below.
    @TaskLocal static var showCandidate: (@MainActor (Request, UIViewController, QueueConfirmation.Shortcut?, Bool) -> Void)? = nil

    /// Presents the sheet, after waiting a moment for the solver so a quick
    /// answer lands with it. A request that cannot be met has no changes to
    /// show: its report is the sheet, and closing the report closes it.
    /// Under `takesPlainChanges` the wait is longer, since an answer that
    /// needs no sheet shows none.
    static func show(_ request: Request, from host: UIViewController, shortcut: QueueConfirmation.Shortcut? = nil) async {
        if let showCandidate {
            showCandidate(request, host, shortcut, takesPlainChanges)
            return
        }
        let revision = PackageQueue.shared.revision
        let shortcut: QueueConfirmation.Shortcut? = if case .updateAll = request { .batchUpdate } else { shortcut }
        let controller = QueueChangeController(request: request, shortcut: takesPlainChanges ? nil : shortcut)
        controller.source = host
        if takesPlainChanges {
            await controller.prepare(within: 1)
            if await controller.takeIfPlain(at: revision) { return }
        } else {
            await controller.prepare(within: 0.2)
        }
        // A slow swipe must not present a sheet on a Queue page the user left.
        if case .withdraw = request, let queue = host as? QueueController, !queue.canPresentWithdrawal {
            return
        }
        let root = controller.failure.map {
            report(of: $0, alone: true, recoveryPackage: controller.recoveryPackage, recoveryRemoval: controller.recoveryRemoval)
        } ?? controller
        host.present(UINavigationController.halfSheet(root: root), animated: true)
    }

    /// `alone` when the report is all the sheet holds, and so closes it.
    private static func report(
        of failure: ResolutionFailure,
        alone: Bool,
        recoveryPackage: Package? = nil,
        recoveryRemoval: String? = nil
    ) -> UIViewController {
        // the page reads the report as it opens: this failure, and only it
        PackageActionReport.shared.clear()
        PackageActionReport.shared.record(failure.message, checks: failure.checks)
        return PackageDiagnosticController(
            closesSheet: alone,
            recoveryPackage: recoveryPackage,
            recoveryRemoval: recoveryRemoval
        )
    }

    /// Recovery Mode is for one archive the user already has, never a
    /// repository candidate or a mixed queue whose consequences are unclear.
    private var recoveryPackage: Package? {
        guard case let .actions(actions) = request,
              actions.count == 1,
              case let .install(package) = actions[0],
              package.localFileURL != nil,
              package.isSupportedOnDevice
        else { return nil }
        return package
    }

    /// A failed single-package removal can offer recovery removal for that
    /// installed package. The helper rechecks protection when it executes.
    private var recoveryRemoval: String? {
        guard case let .actions(actions) = request, actions.count == 1,
              case let .remove(identity) = actions[0],
              let installed = PackageCenter.default.obtainPackageInstallationInfo(with: identity)?.representObject
        else { return nil }
        guard installed.latestMetadata?["status"]?.hasPrefix("hold ") != true,
              PackageQueue.shared.allowSystemRemoval || !Self.isProtected(installed)
        else { return nil }
        return installed.identity
    }

    static func isProtected(_ package: Package) -> Bool {
        let fields = package.latestMetadata ?? [:]
        return fields["essential"] == "yes" || fields["protected"] == "yes"
            || ["apt", "dpkg", "essential", "firmware", "bash", "coreutils",
                "base", "base-files", "base-passwd", "libroot", "roothide"].contains(package.identity)
    }

    init(request: Request, shortcut: QueueConfirmation.Shortcut? = nil) {
        self.request = request
        self.shortcut = shortcut
        super.init(nibName: nil, bundle: nil)
        solve()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    private func prepare(within budget: TimeInterval) async {
        await work?.wait(upTo: budget)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        tableView.backgroundColor = .groupedBackground
        tableView.register(ListContentCell.self, forCellReuseIdentifier: "row")
        tableView.delegate = self
        tableView.dataSource = dataSource
        dataSource.defaultRowAnimation = .fade
        dataSource.headerTitle = { section in
            switch section {
            case let .changes(kind, dependencies): kind.title(dependencies: dependencies)
            case .cleanup: String(localized: "No Longer Needed")
            case .dropped: String(localized: "No Longer Queued")
            case .migration: String(localized: "Needs Another Repository")
            case .note, .queueOnly: nil
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .cleanup:
                String(localized: "These were installed as dependencies and nothing needs them now. Tick one to remove it with the queue.")
            case .migration:
                String(localized: "Held-back updates need these packages from a repository other than the one each was installed from. Migrate and Update installs them from there, and their updates come from there afterwards.")
            case let .note(text):
                text.isEmpty ? nil : text
            case .changes, .dropped, .queueOnly:
                nil
            }
        }
        view.addSubview(tableView)
        view.addSubview(spinner)
        tableView.snp.makeConstraints { x in
            x.edges.equalToSuperview()
        }
        spinner.snp.makeConstraints { x in
            x.center.equalTo(tableView)
        }
        spinner.hidesWhenStopped = true

        // no Cancel: the sheet is pulled down to leave
        title = String(localized: "Queue Changes")
        if #available(iOS 26.0, *) {
            confirmButton.style = .prominent
            shortcutButton.style = .prominent
            openQueueButton.style = .prominent
        }

        // the queue or the packages moved: what the sheet shows is solved again
        NotificationCenter.default.publisher(for: .PackageQueueChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.solve() }
            .store(in: &subscriptions)

        render(animated: false)
    }

    // MARK: - Solving

    private func solve() {
        work?.cancel()
        let request = request
        let ticked = ticked
        work = Task { [weak self] in
            let (result, offer): (Result<PackageQueue.Proposal, ResolutionFailure>, PackageQueue.Migration?) = switch request {
            case let .actions(actions):
                await (PackageQueue.shared.propose(actions, cleanup: ticked), nil)
            case .updateAll, .migrate:
                await Self.proposeUpdate(for: request, cleanup: ticked)
            case let .withdraw(identity):
                await (PackageQueue.shared.proposeWithdrawal(of: identity, cleanup: ticked), nil)
            }
            guard !Task.isCancelled, let self else { return }
            work = nil
            if case .migrate = request {
                moves = offer?.moves ?? [:]
            } else {
                migration = offer
            }
            switch result {
            case let .success(proposal):
                // the refusal did not last, a refresh caught mid-solve: its
                // report leaves as the red line it replaced used to
                if failure != nil, navigationController?.topViewController !== self {
                    navigationController?.popToViewController(self, animated: true)
                }
                self.proposal = proposal
                failure = nil
                self.ticked = proposal.cleanup
                unneeded = proposal.plan?.unneeded ?? [:]
            case let .failure(failure):
                self.failure = failure
                guard let proposal else {
                    // no answer was ever shown: the report takes the sheet over
                    subscriptions.removeAll()
                    navigationController?.setViewControllers(
                        [Self.report(of: failure, alone: true, recoveryPackage: recoveryPackage, recoveryRemoval: recoveryRemoval)],
                        animated: true
                    )
                    return
                }
                // a tick or a queue that moved: the report goes on top, and
                // the way back is the last answer with its own ticks
                self.ticked = proposal.cleanup
                if navigationController?.topViewController === self {
                    navigationController?.pushViewController(
                        Self.report(of: failure, alone: false),
                        animated: true
                    )
                }
            }
            if isViewLoaded {
                render(animated: view.shouldAnimateDiff)
            }
        }
        if isViewLoaded {
            render(animated: view.shouldAnimateDiff)
        }
    }

    private static var migrationNotice: String {
        String(localized: "The packages that change repository are installed from the new one, and their updates come from there afterwards.")
    }

    /// Update All's answer as a proposal, and the migration it offers:
    /// the update as it is, or for `.migrate` the update with the moves,
    /// which a migration no longer needed leaves as it is.
    private static func proposeUpdate(
        for request: Request,
        cleanup: Set<String>?
    ) async -> (Result<PackageQueue.Proposal, ResolutionFailure>, PackageQueue.Migration?) {
        let update: PackageQueue.UpdateAll
        switch await PackageQueue.shared.updateAllActions() {
        case let .success(found): update = found
        case let .failure(failure): return (.failure(failure), nil)
        }
        var actions = update.actions
        var notices = update.notices + update.diagnostics
        if case .migrate = request, let migration = update.migration {
            actions = migration.actions
            notices.append(migrationNotice)
        }
        let proposal = await PackageQueue.shared.propose(actions, cleanup: cleanup, keepingQueued: true, notices: notices)
        return (proposal, update.migration)
    }

    private func toggle(_ name: String) {
        var ticked = ticked ?? []
        if !ticked.insert(name).inserted {
            ticked.remove(name)
        }
        // a package still needed by one left unticked cannot go, and
        // unticking one keeps what it needs
        self.ticked = ResolutionPlan.removable(ticked, unneeded: unneeded)
        solve()
    }

    /// Ticked packages a package still needs, unticked.
    private func blockers(of name: String) -> [String] {
        unneeded[name, default: []].filter { !(ticked ?? []).contains($0) }
    }

    private var shortcutPlan: ResolutionPlan? {
        guard let shortcut, work == nil, failure == nil,
              let proposal, let plan = proposal.plan,
              plan.heldBack.isEmpty, plan.diagnostics.isEmpty, plan.migration == nil,
              migration?.moves.isEmpty != false,
              !plan.recoveryMode, !plan.repairsInstalledSet, QueueInstallChecks.hasDpkg(plan),
              let source, InterfaceHostController.enclosing(source)?.queuePage != nil
        else { return nil }
        let allowsNotices = if case .migrate = request {
            proposal.notices.isEmpty || proposal.notices == [Self.migrationNotice]
        } else {
            proposal.notices.isEmpty
        }
        guard allowsNotices else { return nil }
        let manager = PackageQueue.shared
        guard manager.plan == nil, manager.actions.isEmpty, manager.cleanup.isEmpty, manager.blocked == nil
        else { return nil }
        switch shortcut {
        case .batchUpdate:
            guard proposal.cleanup.isEmpty else { return nil }
            let allowedMoves: Set<String> = if case .migrate = request { Set(moves.keys) } else { [] }
            return Self.isPlainBatchUpdate(plan, actions: proposal.actions, allowedMoves: allowedMoves) ? plan : nil
        case .batchRemove:
            return Self.isPlainRemoval(plan, actions: proposal.actions, cleanup: proposal.cleanup) ? plan : nil
        case let .remove(wanted):
            guard proposal.actions.count == 1, case let .remove(requested) = proposal.actions[0], requested == wanted
            else { return nil }
            return Self.isPlainRemoval(plan, actions: proposal.actions, cleanup: proposal.cleanup) ? plan : nil
        case let .install(wanted):
            guard proposal.cleanup.isEmpty, proposal.actions.count == 1,
                  case let .install(requested) = proposal.actions[0], requested.identity == wanted
            else { return nil }
            return Self.isPlainFreshInstall(requested: requested, in: plan) ? plan : nil
        case let .versionChange(change, wanted):
            guard proposal.cleanup.isEmpty, proposal.actions.count == 1,
                  case let .install(requested) = proposal.actions[0], requested.identity == wanted
            else { return nil }
            return Self.isPlainVersionChange(change, requested: requested, in: plan) ? plan : nil
        }
    }

    static func canReplaceInstalledPackage(_ installed: Package, with target: Package) -> Bool {
        // An unfinished package can resolve to just unpack and configure as
        // well, but repairing it keeps the ordinary confirmation flow.
        installed.latestMetadata?["status"] == "install ok installed"
            && !target.identity.hasPrefix(InstallerJob.selfIdentityPrefix)
            && !isProtected(installed) && !isProtected(target)
    }

    private static func stagesOnlyTouch(_ installs: Set<String>, in plan: ResolutionPlan) -> Bool {
        !plan.stages.isEmpty && plan.stages.allSatisfy { stage in
            if case .remove = stage { return false }
            return Set(stage.identities).isSubset(of: installs)
        }
    }

    private static func stagesOnlyRemove(_ removals: Set<String>, in plan: ResolutionPlan) -> Bool {
        !plan.stages.isEmpty && plan.stages.allSatisfy { stage in
            guard case let .remove(identities) = stage else { return false }
            return Set(identities).isSubset(of: removals)
        }
    }

    private static func isPlainDependency(
        _ package: Package,
        in plan: ResolutionPlan,
        installedByID: [String: Package],
        allowedMoves: Set<String> = []
    ) -> Bool {
        guard package.localFileURL == nil, !package.isCommercial,
              !package.identity.hasPrefix(InstallerJob.selfIdentityPrefix),
              !isProtected(package)
        else { return false }
        if let installed = installedByID[package.identity] {
            guard canReplaceInstalledPackage(installed, with: package),
                  let repository = package.repoRef
            else { return false }
            let origin = plan.snapshot.origins[package.identity]
            return allowedMoves.contains(package.identity) || origin == nil || origin == repository
        }
        return true
    }

    static func isPlainFreshInstall(requested: Package, in plan: ResolutionPlan) -> Bool {
        let installs = Set(plan.install.map(\.identity))
        let plain = plan.install.contains(requested) && plan.remove.isEmpty
            && installs.isDisjoint(with: plan.snapshot.installed.map(\.identity))
            && plan.install.allSatisfy { $0 == requested || $0.localFileURL == nil }
            && stagesOnlyTouch(installs, in: plan)
        return QueueConfirmation.offersInstall(
            requested: requested.identity, queueIsEmpty: true, isPlainInstall: plain,
            installs: installs, requiredBy: plan.requiredBy
        )
    }

    static func isPlainVersionChange(
        _ expected: QueueConfirmation.VersionChange?,
        requested: Package,
        in plan: ResolutionPlan
    ) -> Bool {
        let wanted = requested.identity
        let installedByID = Dictionary(
            plan.snapshot.installed.map { ($0.identity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard plan.remove.isEmpty,
              plan.install.contains(requested),
              let installed = installedByID[wanted],
              let installedVersion = installed.latestVersion,
              let targetVersion = requested.latestVersion,
              canReplaceInstalledPackage(installed, with: requested)
        else { return false }
        let installs = Set(plan.install.map(\.identity))
        guard installs.count == plan.install.count,
              stagesOnlyTouch(installs, in: plan),
              plan.install.allSatisfy({ $0 == requested || isPlainDependency($0, in: plan, installedByID: installedByID) })
        else { return false }
        let change: QueueConfirmation.VersionChange? = if let expected {
            expected
        } else {
            switch Package.compareVersion(targetVersion, b: installedVersion) {
            case .aIsBiggerThenB: .update
            case .aIsSmallerThenB: .downgrade
            case .aIsEqualToB: .reinstall
            case .invalidParameter: nil
            }
        }
        guard let change else { return false }
        return QueueConfirmation.offersVersionChange(
            change, requested: wanted, queueIsEmpty: true, isPlainChange: true,
            installs: installs, requiredBy: plan.requiredBy,
            installedVersion: installedVersion, targetVersion: targetVersion,
            origin: plan.snapshot.origins[wanted], targetRepository: requested.repoRef,
            localArchive: requested.localFileURL != nil
        )
    }

    static func isPlainRemoval(
        _ plan: ResolutionPlan,
        actions: [ResolutionAction],
        cleanup: Set<String>
    ) -> Bool {
        guard !actions.isEmpty else { return false }
        var requested = Set<String>()
        for action in actions {
            guard case let .remove(identity) = action,
                  requested.insert(identity).inserted
            else { return false }
        }
        let removals = Set(plan.remove.map(\.identity))
        let plain = !removals.contains { $0.hasPrefix(InstallerJob.selfIdentityPrefix) }
            && !plan.remove.contains(where: isProtected)
            && stagesOnlyRemove(removals, in: plan)
        return QueueConfirmation.offersRemoval(
            requested: requested, queueIsEmpty: true, isPlainRemoval: plain,
            installsPackages: !plan.install.isEmpty, removals: removals, cleanup: cleanup
        )
    }

    static func isPlainBatchUpdate(
        _ plan: ResolutionPlan,
        actions: [ResolutionAction],
        allowedMoves: Set<String> = []
    ) -> Bool {
        guard plan.remove.isEmpty, !actions.isEmpty, !plan.install.isEmpty else { return false }
        var requestedPackages: [Package] = []
        var requestedIDs = Set<String>()
        for action in actions {
            guard case let .install(package) = action,
                  requestedIDs.insert(package.identity).inserted
            else { return false }
            requestedPackages.append(package)
        }
        let planSet = Set(plan.install)
        let installs = Set(plan.install.map(\.identity))
        guard installs.count == plan.install.count,
              requestedPackages.allSatisfy(planSet.contains),
              stagesOnlyTouch(installs, in: plan),
              QueueConfirmation.coveredByDependencies(of: requestedIDs, installs: installs, requiredBy: plan.requiredBy)
        else { return false }
        let installedByID = Dictionary(
            plan.snapshot.installed.map { ($0.identity, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let requestedMatches = requestedPackages.allSatisfy { target in
            guard let installed = installedByID[target.identity],
                  let installedVersion = installed.latestVersion,
                  let targetVersion = target.latestVersion,
                  target.localFileURL == nil, !target.isCommercial,
                  canReplaceInstalledPackage(installed, with: target)
            else { return false }
            return QueueConfirmation.matchesVersionChange(
                .update, installedVersion: installedVersion, targetVersion: targetVersion,
                origin: plan.snapshot.origins[target.identity], targetRepository: target.repoRef,
                allowRepositoryMove: allowedMoves.contains(target.identity)
            )
        }
        guard requestedMatches else { return false }
        return plan.install.allSatisfy { package in
            requestedIDs.contains(package.identity)
                || isPlainDependency(package, in: plan, installedByID: installedByID, allowedMoves: allowedMoves)
        }
    }

    private func commit(_ confirmation: QueueConfirmation = .queueOnly, opensQueue: Bool = true) {
        guard confirming == nil, confirmation.accepts(plan: shortcutPlan?.id) else { return }
        if let work {
            // Ordinary Confirm may follow a tick's new answer. A shortcut
            // must instead wait for the user to confirm the new preview.
            Task { [weak self] in
                await work.value
                self?.commit(opensQueue: opensQueue)
            }
            return
        }
        guard let proposal else { return }
        // solved against the catalogue as it was: a refresh may have
        // written it since
        confirming = Task { [weak self] in
            let currency = await PackageQueue.shared.currency(of: proposal)
            guard let self else { return }
            confirming = nil
            // a tick or a queue that moved during the check: Confirm takes
            // what the sheet shows now
            guard viewIfLoaded?.window != nil, navigationController?.isBeingDismissed != true else { return }
            guard confirmation.accepts(plan: shortcutPlan?.id) else { return }
            guard work == nil, self.proposal?.plan?.id == proposal.plan?.id,
                  self.proposal?.cleanup == proposal.cleanup
            else {
                if confirmation.executionIntent == nil { commit(opensQueue: opensQueue) }
                return
            }
            switch currency {
            case .current:
                await take(proposal, confirmation: confirmation, opensQueue: opensQueue)
            case .moved:
                solve()
            case let .withdrawn(packages):
                let names = ListFormatter.localizedString(byJoining: packages.map(name(of:)))
                presentConfirmation(
                    title: "Repositories Changed",
                    message: "While you reviewed this change, a refresh updated or removed these packages: \(names). Check the change again before you confirm.",
                    confirmTitle: "Check Again"
                ) { [weak self] in
                    PackageQueue.shared.readCatalogue()
                    self?.solve()
                }
            }
        }
    }

    /// Takes the answer without the sheet when there is nothing in it to
    /// read or decide: the queue changes by the requested package alone, no
    /// notice, no unneeded package to tick, and the catalogue it was solved
    /// with is still the one there is. Everything else, a solve
    /// still running included, is the sheet's, which `show` presents.
    private func takeIfPlain(at revision: Int) async -> Bool {
        let manager = PackageQueue.shared
        guard work == nil, failure == nil, let proposal, proposal.notices.isEmpty,
              proposal.revision == revision, manager.revision == revision, manager.blocked == nil
        else { return false }
        let (changes, dropped) = diff
        let plain = switch request {
        case let .actions(actions):
            dropped.isEmpty && changes.count == 1
                && Set(actions.map(\.identity)) == [changes[0].package.identity]
        case let .withdraw(identity):
            changes.isEmpty && dropped.map(\.package.identity) == [identity]
                && manager.actions.contains { $0.identity == identity }
                && manager.notices.isEmpty
                && proposal.actions.map(\.identity) == manager.actions.map(\.identity).filter { $0 != identity }
                && proposal.cleanup == manager.cleanup
                && proposal.plan.map {
                    $0.diagnostics.isEmpty && $0.heldBack.isEmpty && $0.migration == nil
                        && !$0.repairsInstalledSet && !$0.recoveryMode
                } != false
        case .updateAll, .migrate:
            false
        }
        guard plain else { return false }
        if proposal.plan?.remove.isEmpty == false, !unneeded.isEmpty {
            return false
        }
        switch await PackageQueue.shared.currency(of: proposal) {
        case .current:
            // Execute can be tapped while currency is checked without
            // changing the queue revision. Do not override that intent.
            if case .withdraw = request,
               (source as? QueueController)?.canWithdrawWithoutPreview(at: revision) != true
            {
                return false
            }
            guard manager.commit(proposal) else {
                solve()
                return false
            }
            announce()
            return true
        case .moved:
            solve()
            return false
        case .withdrawn:
            // Confirm asks to check again, in the sheet
            return false
        }
    }

    /// The proposal becomes the queue, and the sheet leaves.
    private func take(_ proposal: PackageQueue.Proposal, confirmation: QueueConfirmation, opensQueue: Bool) async {
        let navigator = navigationController
        let interface = source.flatMap { InterfaceHostController.enclosing($0) }
        let queue = interface?.queuePage
        guard PackageQueue.shared.commit(proposal) else {
            // the queue moved under the sheet; its notification solves again
            return solve()
        }
        // the commit's own notification is not a reason to solve again
        subscriptions.removeAll()
        guard let intent = confirmation.executionIntent, let plan = proposal.plan,
              let navigator, let interface, let queue, let source
        else {
            if opensQueue, proposal.plan != nil, let navigator, let interface, let queue {
                await navigator.dismissFinishing(animated: true)
                if interface.queuePage === queue { interface.selectQueue() }
            } else {
                dismiss(animated: true)
            }
            announce()
            return
        }
        await navigator.dismissFinishing(animated: true)
        guard interface.queuePage === queue else { return }
        queue.startQuickOperation(intent, plan: plan, from: source)
    }

    /// What the queue was just told, at the top of the screen.
    private func announce() {
        let withdrawn = if case .withdraw = request {
            true
        } else {
            false
        }
        SPIndicator.present(
            title: withdrawn ? String(localized: "Removed from Queue") : String(localized: "Added to Queue"),
            message: nil,
            preset: .done,
            haptic: .success,
            from: .top,
            completion: nil
        )
    }

    // MARK: - Content

    /// The queue's plan against the proposal's, entries that differ.
    private var diff: (changes: [QueueChange], dropped: [QueueChange]) {
        guard let proposal else { return ([], []) }
        let manager = PackageQueue.shared
        let before = QueueChange.changes(of: manager.plan, requested: Set(manager.actions.map(\.identity)))
        let after = QueueChange.changes(of: proposal.plan, requested: Set(proposal.actions.map(\.identity)))
        let order: (QueueChange, QueueChange) -> Bool = {
            ($0.kind.rawValue, self.name(of: $0.package)) < ($1.kind.rawValue, self.name(of: $1.package))
        }
        return (
            after.values.filter { before[$0.package.identity] != $0 }.sorted(by: order),
            before.filter { after[$0.key] == nil }.map(\.value).sorted(by: order)
        )
    }

    private func name(of package: Package) -> String {
        PackageCenter.default.name(of: package)
    }

    private func render(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        let (changes, dropped) = diff
        let shortcutID = shortcutPlan?.id
        let offersShortcut = shortcutID != nil
        if let proposal {
            for group in QueueChange.sections(of: changes) {
                let section = Section.changes(group.kind, dependencies: group.dependencies)
                snapshot.appendSections([section])
                snapshot.appendItems(group.changes.map(Row.change), toSection: section)
            }
            // unneeded dependencies are offered when the queue removes something
            if proposal.plan?.remove.isEmpty == false, !unneeded.isEmpty {
                snapshot.appendSections([.cleanup])
                snapshot.appendItems(unneeded.keys.sorted().map(Row.cleanup), toSection: .cleanup)
            }
            if !dropped.isEmpty {
                snapshot.appendSections([.dropped])
                snapshot.appendItems(dropped.map(Row.dropped), toSection: .dropped)
            }
            if case .updateAll = request, let migration, !migration.moves.isEmpty {
                let installed = Dictionary(
                    PackageCenter.default.index.obtainInstalledPackageList().map { ($0.identity, $0.latestVersion) },
                    uniquingKeysWith: { a, _ in a }
                )
                let rows = migration.moves.values
                    .map { QueueChange(kind: .update, package: $0.package, current: installed[$0.package.identity] ?? nil, requested: false) }
                    .sorted { $0.name < $1.name }
                snapshot.appendSections([.migration])
                snapshot.appendItems(rows.map(Row.move) + [.migrate], toSection: .migration)
            }
            let unchanged = changes.isEmpty && dropped.isEmpty
            let lines = proposal.notices
            let keepingShortcut = work != nil && navigationItem.rightBarButtonItem === shortcutButton
            let showsShortcut = offersShortcut || keepingShortcut
            if !lines.isEmpty || (!showsShortcut && unchanged) {
                let note = Section.note(lines.joined(separator: "\n\n"))
                snapshot.appendSections([note])
                if unchanged {
                    snapshot.appendItems([.unchanged], toSection: note)
                }
            }
            if showsShortcut {
                snapshot.appendSections([.queueOnly])
                snapshot.appendItems([.queueOnly], toSection: .queueOnly)
            }
        }
        snapshot.reconfigureItems(survivingFrom: dataSource.snapshot())
        if let shortcutID {
            // A tap cannot authorize the incoming plan while the previous
            // preview is still leaving the screen.
            let renderID = UUID()
            shortcutRender = renderID
            displayedShortcutPlan = nil
            shortcutButton.isEnabled = false
            dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
                guard let self, shortcutRender == renderID, shortcutPlan?.id == shortcutID else { return }
                displayedShortcutPlan = shortcutID
                shortcutButton.isEnabled = true
            }
        } else {
            shortcutRender = nil
            displayedShortcutPlan = nil
            shortcutButton.isEnabled = false
            dataSource.apply(snapshot, animatingDifferences: animated)
        }

        if work == nil {
            spinner.stopAnimating()
        } else if proposal == nil {
            spinner.startAnimating()
        }
        // a solve in flight leaves the last answer on screen, and the button with it,
        // so a tick does not blink it
        let unchanged = changes.isEmpty && dropped.isEmpty
        confirmButton.isEnabled = !unchanged
        // an answer that changes nothing, with a queue to open
        let queuedPlan = PackageQueue.shared.plan?.id
        let queuedRevision = PackageQueue.shared.revision
        openQueueButton.menu = if unchanged, proposal != nil, queuedPlan != nil,
                                  QueueConfirmation.offersQueuedExecution(PackageQueue.shared) {
            UIMenu(children: [UIAction(title: String(localized: "Execute Queue"), image: UIImage(systemName: "play.fill")) { [weak self] _ in
                guard let self, let source, let navigator = navigationController,
                      let queue = InterfaceHostController.enclosing(source)?.queuePage,
                      PackageQueue.shared.plan?.id == queuedPlan, PackageQueue.shared.revision == queuedRevision
                else { return }
                Task { [weak source, weak queue] in
                    await navigator.dismissFinishing(animated: true)
                    guard let source, let queue,
                          PackageQueue.shared.plan?.id == queuedPlan, PackageQueue.shared.revision == queuedRevision
                    else { return }
                    queue.executeQueued(from: source)
                }
            }])
        } else { nil }
        let keepingShortcut = work != nil && proposal != nil && navigationItem.rightBarButtonItem === shortcutButton
        let button = if offersShortcut || keepingShortcut {
            shortcutButton
        } else if unchanged && proposal != nil && PackageQueue.shared.plan != nil {
            openQueueButton
        } else {
            confirmButton
        }
        if navigationItem.rightBarButtonItem !== button {
            navigationItem.setRightBarButton(button, animated: animated)
        }
    }

    private func content(for row: Row) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.subtitleCell()
        content.textProperties.font = .body
        content.secondaryTextProperties.font = .footnote
        content.secondaryTextProperties.color = .textSubtitle
        switch row {
        case let .change(change):
            var details = change.details(in: proposal?.plan, cleanup: proposal?.cleanup ?? [])
            if let move = moves[change.package.identity] {
                details.insert(repositoryMove(from: move.origin, to: move.package.repoRef), at: 0)
            }
            content = change.content(icon: icons.icon(of: change.package), details: details)
        case let .move(change):
            let identity = change.package.identity
            var details: [String] = []
            if let origin = migration?.moves[identity]?.origin {
                details.append(repositoryMove(from: origin, to: change.package.repoRef))
            }
            if let dependents = migration?.requiredBy[identity], !dependents.isEmpty {
                details.append(String(localized: "Required by \(ListFormatter.localizedString(byJoining: dependents))"))
            }
            content = change.content(icon: icons.icon(of: change.package), details: details)
        case .migrate:
            content = .cell()
            content.attributedText = plainTitle(String(localized: "Migrate and Update"), color: .buttonNormal)
        case .queueOnly:
            content = .cell()
            content.attributedText = plainTitle(String(localized: "Only Add to Queue"), color: .buttonNormal)
        case let .dropped(change):
            content = change.content(icon: icons.icon(of: change.package), details: [], muted: true)
        case let .cleanup(name):
            let blockedBy = blockers(of: name)
            let package = proposal?.plan?.snapshot.installed.first { $0.identity == name }
            content.image = UIImage(systemName: (ticked ?? []).contains(name) ? "checkmark.circle.fill" : "circle")
            content.imageProperties.tintColor = blockedBy.isEmpty ? .buttonNormal : .textSubtitle
            content.attributedText = plainTitle(
                package.map(self.name(of:)) ?? name,
                color: blockedBy.isEmpty ? .textTitle : .textSubtitle
            )
            var subtitle = [package?.latestVersion ?? ""]
            if !blockedBy.isEmpty {
                let installed = proposal?.plan?.snapshot.installed ?? []
                let names = blockedBy.map { dependent in
                    installed.first { $0.identity == dependent }.map(self.name(of:)) ?? dependent
                }
                subtitle.append(String(localized: "Required by \(ListFormatter.localizedString(byJoining: names))"))
            }
            content.secondaryText = subtitle.filter { !$0.isEmpty }.joined(separator: " · ")
        case .unchanged:
            content = .cell()
            content.image = UIImage(systemName: "checkmark.circle")
            content.imageProperties.tintColor = .textSubtitle
            // nothing to add to an empty queue, or nothing to take out of
            // one, is not "already queued"
            let adding = if case .withdraw = request {
                false
            } else {
                true
            }
            content.attributedText = plainTitle(
                adding && proposal?.plan != nil
                    ? String(localized: "Already in the queue")
                    : String(localized: "No changes"),
                color: .textSubtitle
            )
        }
        return content
    }

    /// "Old Repository → New Repository", each by the name the
    /// Repositories list shows.
    private func repositoryMove(from origin: URL, to destination: URL?) -> String {
        func name(_ url: URL) -> String {
            RepositoryCenter.default.obtainImmutableRepository(withUrl: url)?.nickName ?? url.host ?? url.absoluteString
        }
        return "\(name(origin)) → \(destination.map(name) ?? "")"
    }

    /// A row's text that is not a change's. It says that it is not struck
    /// through, as a change's does: a label keeps a removal's strikethrough
    /// through any later text that does not mention one.
    private func plainTitle(_ text: String, color: UIColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: UIFont.body,
            .foregroundColor: color,
            .strikethroughStyle: 0,
        ])
    }

    /// A change row's version, at the trailing edge so the name keeps one
    /// line to itself. The row keeps its label across redraws: a new one
    /// would grow in from nothing on every tick.
    private func versionLabel(for row: Row, reusing reused: UILabel?) -> UIView? {
        switch row {
        case let .change(change), let .dropped(change), let .move(change):
            let label = reused ?? UILabel()
            label.font = .footnote.monospacedDigitFont
            label.textColor = .textSubtitle
            if label.text != change.versions {
                label.text = change.versions
                label.sizeToFit()
            }
            return label
        default:
            return nil
        }
    }

    private func redraw() {
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Only a cleanup row that can be toggled answers a touch. The rest are
    /// a report: a cell that never highlights cannot keep the grey ground,
    /// whatever row it is reused for.
    func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .cleanup(name): blockers(of: name).isEmpty
        case .migrate, .queueOnly: true
        default: false
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .cleanup(name) where blockers(of: name).isEmpty:
            toggle(name)
        case .migrate:
            let next = QueueChangeController(request: .migrate, shortcut: .batchUpdate)
            next.source = source
            navigationController?.pushViewController(next, animated: true)
        case .queueOnly where shortcutPlan != nil:
            commit(opensQueue: false)
        default:
            break
        }
    }
}
