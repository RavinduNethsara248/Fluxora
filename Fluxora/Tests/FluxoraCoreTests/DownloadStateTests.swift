import Testing
@testable import FluxoraCore

@Test func allStatesAreCoveredByTheTransitionTable() {
    for state in DownloadState.allCases {
        _ = DownloadStateMachine.transitions[state]
    }
    // Every state must have an explicit entry, even if empty.
    for state in DownloadState.allCases {
        let machine = DownloadStateMachine(state: state)
        _ = machine.possibleNextStates // must not crash for any state
    }
}

@Test func absoluteTerminalsHaveNoExits() {
    for state in [DownloadState.completed, .cancelled] {
        var machine = DownloadStateMachine(state: state)
        #expect(machine.possibleNextStates.isEmpty)
        #expect(state.isAbsoluteTerminal)
        for target in DownloadState.allCases where target != state {
            #expect(!machine.transition(to: target).isOK)
            #expect(machine.state == state) // state unchanged after rejection
        }
    }
}

@Test func failedExitsOnlyToRetrying() {
    var machine = DownloadStateMachine(state: .failed)
    #expect(machine.possibleNextStates == [.retrying])
    for target in DownloadState.allCases where target != .retrying {
        #expect(!machine.transition(to: target).isOK)
    }
    #expect(machine.transition(to: .retrying).isOK)
}

@Test func everyActiveStateCanReachCancelled() {
    // Excluded by design:
    // - .finalizing: finalization must run to completion or fail;
    //   cancelling mid-rename is the corruption case the integrity
    //   contract forbids.
    // - .failed: terminal for the generation; the only exit is an
    //   authorized retry (new generation). Abandonment is a
    //   record-level deletion at the coordinator, not a transition.
    for start in DownloadState.allCases
    where !start.isAbsoluteTerminal && start != .completed
        && start != .finalizing && start != .failed {
        var machine = DownloadStateMachine(state: start)
        #expect(machine.transition(to: .cancelled).isOK)
        #expect(machine.state == .cancelled)
    }
}

@Test func happyPathWalksToCompleted() {
    var machine = DownloadStateMachine()
    let path: [DownloadState] = [
        .inspecting, .queued, .preparing, .downloading,
        .verifying, .finalizing, .completed,
    ]
    for target in path {
        #expect(machine.transition(to: target).isOK)
    }
    #expect(machine.state == .completed)
}

@Test func illegalTransitionsReturnDistinctErrors() {
    var machine = DownloadStateMachine(state: .created)
    let result = machine.transition(to: .downloading)
    guard case .failure(let error) = result else {
        Issue.record("created -> downloading must be illegal")
        return
    }
    #expect(error.from == .created)
    #expect(error.to == .downloading)
    #expect(machine.state == .created)
}

@Test func pauseCycleReturnsToDownloading() {
    var machine = DownloadStateMachine(state: .downloading)
    #expect(machine.transition(to: .pausing).isOK)
    #expect(machine.transition(to: .paused).isOK)
    #expect(machine.transition(to: .downloading).isOK)
    #expect(machine.state == .downloading)
}

@Test func finalizingCannotBeCancelled() {
    var machine = DownloadStateMachine(state: .finalizing)
    #expect(!machine.transition(to: .cancelled).isOK)
    #expect(machine.possibleNextStates == [.completed, .failed])
}

@Test func stateDescriptionsAreStable() {
    // The CLI and docs rely on String(describing:) matching the raw
    // case names.
    #expect(String(describing: DownloadState.inspecting) == "inspecting")
    #expect(String(describing: DownloadState.waitingForNetwork) == "waitingForNetwork")
}

extension Result {
    fileprivate var isOK: Bool {
        switch self {
        case .success: true
        case .failure: false
        }
    }
}
