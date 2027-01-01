import 'service.dart';

const aiNames = {
  AiService.claude: 'Claude',
  AiService.openAI: 'OpenAI',
  AiService.google: 'Google',
  AiService.openRouter: 'OpenRouter',
  AiService.ollama: 'Ollama',
  AiService.lmStudio: 'LM Studio',
  AiService.other: 'Other',
};

String aiFaultMessage(AiFault fault, String who) => switch (fault) {
  AiFault.wrongKey => '$who did not take this key. Change the key.',
  AiFault.quota => 'Your $who account has no money left. Add some on its site, then try again.',
  AiFault.rateLimit => 'Too many requests. Wait a minute and try again.',
  AiFault.offline => 'No connection. Check your network and try again.',
  AiFault.server => '$who is having trouble. Try again later.',
  AiFault.address => 'Check the model name and the service address.',
  AiFault.malformed => 'The reply could not be read. Check the service and try again.',
  AiFault.timeout => 'The service stopped answering. Try again later.',
  AiFault.capped => '$who cut the answer short. Try again or pick another model.',
  AiFault.refused => 'The model declined this request. Try different words.',
  AiFault.empty => 'The model sent nothing. Try different words.',
  AiFault.incomplete => 'The HTML page was cut short.',
  AiFault.noPage => 'The reply contained no HTML page.',
  AiFault.multiplePages => 'The reply contained more than one HTML page.',
  AiFault.changed => 'The visual changed while you waited.',
  AiFault.saveFailed => 'Canvelis could not save this version.',
  AiFault.tooLarge => 'The visual is too large. Ask for a simpler one.',
  AiFault.referenceUnavailable => 'For references, choose Claude $defaultModel or OpenAI gpt-4.1-mini.',
  AiFault.referenceChanged => 'A reference changed. Pick it again.',
  AiFault.referenceLimit => 'This question reached the reference limit. Ask about a smaller part.',
  AiFault.storage => 'Unlock your key store and try again.',
};
