import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/subagent/subagent_models.dart';
import 'package:gerald_overlay/agent/subagent/subagent_provider_config.dart';

void main() {
  group('SubAgentProviderConfig resolution', () {
    test('dedicated subagent.* credentials are used when set', () {
      final config = SubAgentProviderConfig.resolve(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: 'sub-key-1234',
        subagentModel: 'deepseek-chat',
        metaApiKey: 'meta-key-9999',
        metaModel: 'muse-ember-1.1',
      );
      expect(config.baseUrl, 'https://api.aimlapi.com/v1');
      expect(config.apiKey, 'sub-key-1234');
      expect(config.model, 'deepseek-chat');
      // A dedicated config is NOT the fallback path.
      expect(config.usingFallbackCredentials, isFalse);
      expect(config.isUsable, isTrue);
      // The main Meta key never leaks into a dedicated worker config.
      expect(config.apiKey, isNot('meta-key-9999'));
    });

    test('unset subagent key falls back to the Meta credentials', () {
      final config = SubAgentProviderConfig.resolve(
        metaApiKey: 'meta-key-9999',
        metaModel: 'muse-ember-1.1',
      );
      expect(config.baseUrl, SubAgentProviderConfig.metaBaseUrl);
      expect(config.baseUrl, 'https://api.meta.ai/v1');
      expect(config.apiKey, 'meta-key-9999');
      expect(config.model, 'muse-ember-1.1');
      expect(config.usingFallbackCredentials, isTrue);
      expect(config.isUsable, isTrue);
    });

    test('blank/whitespace subagent key also falls back', () {
      final config = SubAgentProviderConfig.resolve(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: '   ',
        subagentModel: 'deepseek-chat',
        metaApiKey: 'meta-key-9999',
        metaModel: 'muse-ember-1.1',
      );
      expect(config.apiKey, 'meta-key-9999');
      expect(config.baseUrl, SubAgentProviderConfig.metaBaseUrl);
      expect(config.usingFallbackCredentials, isTrue);
    });

    test('nothing configured is honestly not usable', () {
      final config = SubAgentProviderConfig.resolve();
      expect(config.apiKey, '');
      expect(config.isUsable, isFalse);
      expect(config.usingFallbackCredentials, isTrue);
    });

    test('a dedicated key with blank base/model uses the documented defaults', () {
      final config = SubAgentProviderConfig.resolve(subagentApiKey: 'sub-key');
      expect(config.baseUrl, SubAgentProviderConfig.defaultBaseUrl);
      expect(config.baseUrl, SubAgentConfig.defaultBaseUrl);
      expect(config.model, SubAgentProviderConfig.defaultModel);
      expect(config.model, SubAgentConfig.defaultModel);
      expect(config.usingFallbackCredentials, isFalse);
      expect(config.isUsable, isTrue);
    });
  });

  group('reasoningEffort is Meta-only', () {
    test('forwarded for the Meta endpoint', () {
      final config = SubAgentProviderConfig.resolve(
        metaApiKey: 'meta-key-9999',
        metaModel: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
      );
      expect(config.baseUrl, SubAgentProviderConfig.metaBaseUrl);
      expect(config.reasoningEffort, 'minimal');
    });

    test('dropped for a non-Meta provider (parameter omitted)', () {
      final config = SubAgentProviderConfig.resolve(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: 'sub-key',
        subagentModel: 'deepseek-chat',
        reasoningEffort: 'minimal',
      );
      // Unknown parameters 400 on some OpenAI-compatible endpoints, so the
      // value must be blank and therefore omitted from the request body.
      expect(config.reasoningEffort, '');
      expect(config.toSubAgentConfig().reasoningEffort, '');
    });

    test('meta base url matching tolerates case and trailing slashes', () {
      expect(SubAgentProviderConfig.isMetaBaseUrl('https://api.meta.ai/v1'), isTrue);
      expect(
        SubAgentProviderConfig.isMetaBaseUrl(' HTTPS://API.META.AI/v1/ '),
        isTrue,
      );
      expect(SubAgentProviderConfig.isMetaBaseUrl('https://api.aimlapi.com/v1'), isFalse);
      expect(SubAgentProviderConfig.isMetaBaseUrl(''), isFalse);
      expect(
        SubAgentProviderConfig.reasoningEffortFor(
          baseUrl: 'https://api.aimlapi.com/v1',
          reasoningEffort: 'minimal',
        ),
        '',
      );
      expect(
        SubAgentProviderConfig.reasoningEffortFor(
          baseUrl: 'https://api.meta.ai/v1',
          reasoningEffort: ' high ',
        ),
        'high',
      );
      expect(
        SubAgentProviderConfig.reasoningEffortFor(
          baseUrl: 'https://api.meta.ai/v1',
          reasoningEffort: '   ',
        ),
        '',
      );
    });
  });

  group('limits and config projection', () {
    test('toSubAgentConfig carries the resolved provider fields', () {
      final config = SubAgentProviderConfig.resolve(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: 'sub-key',
        subagentModel: 'deepseek-chat',
      ).toSubAgentConfig();
      expect(config.baseUrl, 'https://api.aimlapi.com/v1');
      expect(config.apiKey, 'sub-key');
      expect(config.model, 'deepseek-chat');
      expect(config.maxSteps, SubAgentConfig.defaultMaxSteps);
      expect(config.timeout, SubAgentConfig.defaultTimeout);
      expect(config.isUsable, isTrue);
    });

    test('maxSteps and timeout are clamped, never unbounded', () {
      final low = SubAgentProviderConfig.resolve(
        subagentApiKey: 'sub-key',
        maxSteps: 0,
        timeout: const Duration(seconds: 1),
      ).toSubAgentConfig();
      expect(low.maxSteps, SubAgentConfig.minSteps);
      expect(low.timeout, SubAgentConfig.minTimeout);

      final high = SubAgentProviderConfig.resolve(
        subagentApiKey: 'sub-key',
        maxSteps: 999,
        timeout: const Duration(hours: 2),
      ).toSubAgentConfig();
      expect(high.maxSteps, SubAgentConfig.maxStepsCap);
      expect(high.timeout, SubAgentConfig.maxTimeout);
    });

    test('toString never renders the api key', () {
      final config = SubAgentProviderConfig.resolve(subagentApiKey: 'sk-supersecret123');
      expect(config.toString().contains('sk-supersecret123'), isFalse);
      expect(SubAgentConfig(apiKey: 'sk-supersecret123').toString().contains('sk-supersecret123'), isFalse);
    });
  });
}
