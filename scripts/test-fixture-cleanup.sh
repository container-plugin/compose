#!/bin/sh
set -eu

swift=${1:-swift}
set -- removingLifecycleFixturesReleasesAttachedReaders \
    abandonedLogPayloadDoesNotBlockAttachedReader \
    attachedReplicaDoesNotBlockOnAnAbandonedPeerGate listingWithAnAbandonedStartGateDoesNotBlock \
    removingProviderFixturesReleasesAttachedWorkersAndListeners \
    removingProviderFixturesReleasesTheStandardAttachedReader \
    stoppingProviderWithAnAbandonedGateDoesNotBlock stoppingReplicaWithAnAbandonedGateDoesNotBlock \
    foregroundInterruptionReleasesNativeWorkers failedStartBookkeepingReleasesTheAttachedWorker \
    completionTimeoutReleasesTheUnsupervisedAttachment nativeLogReadersReleaseTheirDescendants \
    firstContainerListCancellationReleasesDescendants stagedOutputReleasesHelpersAndRollsBackOnInterruption \
    autoRemovingCLIReleasesNativeWorkers detachedInitInterruptReleasesUnresponsiveNativeWorkers \
    initCancellationBeforeLaunchDiscardsStagedResources \
    initCancellationAfterPublicationBeforeAcknowledgementWaitsForRemoval \
    interruptReleasesInitWorkersWhileStdoutIsBackpressured attachedHookDeliversBufferedOutputToASlowReader \
    attachedRunInterruptReleasesStartupWorkers stopAndWaitReleasePreStopHookDescendants \
    foregroundSecondInterruptReleasesBlockedPreStopHook foregroundInterruptReleasesPreStopDuringRecreate \
    upWatchInterruptReapsAnUnresponsiveInventoryClient \
    upWatchShutdownReleasesBlockedWorkers standaloneWatchReleasesBlockedWorkers \
    upWatchSecondInterruptStopsAnUnresponsiveRestart upWatchReturnsANaturalExitDuringRestart
filter=$(IFS='|'; printf '%s' "$*")
exec python3 "$(dirname "$0")/fixture-cleanup.py" "$swift" "$filter"
