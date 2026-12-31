#!/bin/bash
# Usage: build.sh <output program>. Compiles the runner with the app's own
# cleanup sources, so it sends what WorkFlow sends.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$here/../../../OpenSuperWhisper"
sources=()
for name in \
  Design/{FilterChips,WorkFlowDesign} \
  Models/{CustomCleanupFilter,PasteStyle,RemovedAppRules,VocabularyEntry} \
  Services/{AnthropicCleanupService,BedrockCleanupService,BedrockPricing,ChatGPTPlanAuth,ChatGPTPlanCleanupService} \
  Services/{CleanupConnectionWarmer,CleanupDeadline,CleanupDisposition,CleanupGuard,CleanupProvider,CleanupRequesting,CleanupRetry} \
  Services/{AutoLearnedStore,AutoLearner,CorrectionAlignment,CorrectionLearning,FilterAssistant,FilterAutoSelector,FilterTraining,FilterUseIn,HesitationFilter,HomeworkNumberFormatter} \
  Services/{LoopbackCallbackListener,MathNotationGuard,OpenAIChatCleanupService,ProviderErrorText,SpokenNumberParser} Utils/SavedList \
  Services/{SubjectSignals,TranscriptCleanupPipeline,TypedRules} \
  Utils/{AppIdentity,AppPreferences,BedrockCredentialStore,BrandPalette,CleanupCredentialStore,LanguageUtil,LegacyCredentialMigration}; do
  sources+=("$app/$name.swift")
done
xcrun swiftc -swift-version 5 "$here/main.swift" "$here/AppStandIns.swift" "${sources[@]}" -o "$1"
