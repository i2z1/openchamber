import { describe, expect, test } from 'bun:test';

import { LOCALES } from '@/lib/i18n';
import {
  EXTRA_WALKTHROUGH_LANGUAGES,
  WALKTHROUGH_LANGUAGES,
  firstWalkthroughLanguage,
  isWalkthroughLanguage,
  persistWalkthroughLanguage,
  readPersistedWalkthroughLanguage,
  walkthroughLanguageDirection,
  walkthroughLanguageLabelText,
} from './languages';

describe('walkthrough languages', () => {
  test('the list is the interface locales plus the fork extras', () => {
    expect(WALKTHROUGH_LANGUAGES).toEqual([...LOCALES, ...EXTRA_WALKTHROUGH_LANGUAGES]);
    for (const locale of LOCALES) {
      expect(isWalkthroughLanguage(locale)).toBe(true);
    }
    expect(isWalkthroughLanguage('ru')).toBe(true);
  });

  test('a tag the walkthrough cannot write in is not a walkthrough language', () => {
    expect(isWalkthroughLanguage('xx')).toBe(false);
    expect(isWalkthroughLanguage('ru-RU')).toBe(false);
    expect(isWalkthroughLanguage(null)).toBe(false);
    expect(isWalkthroughLanguage(undefined)).toBe(false);
  });

  test('browser tags resolve exact first, then base language', () => {
    expect(firstWalkthroughLanguage(['ru-RU'])).toBe('ru');
    expect(firstWalkthroughLanguage(['de-DE', 'ru'])).toBe('de');
    expect(firstWalkthroughLanguage(['fr'])).toBe('fr');
    expect(firstWalkthroughLanguage(['zh_CN'])).toBe('zh-CN');
    expect(firstWalkthroughLanguage(['zh'])).toBe('zh-CN');
    expect(firstWalkthroughLanguage(['zh-SG'])).toBe('zh-CN');
    expect(firstWalkthroughLanguage(['pt'])).toBe('pt-BR');
    expect(firstWalkthroughLanguage(['es-MX', 'ru-RU'])).toBe('es');
    expect(firstWalkthroughLanguage(['xx-XX', 'yy'])).toBeUndefined();
    expect(firstWalkthroughLanguage([])).toBeUndefined();
  });

  test('an extra language keeps its own label and lays out left to right', () => {
    expect(walkthroughLanguageLabelText('ru', () => 'labelled')).toBe('Русский');
    expect(walkthroughLanguageLabelText('de', (locale) => (locale === 'de' ? 'German' : 'other'))).toBe('German');
    expect(walkthroughLanguageDirection('ru')).toBe('ltr');
    expect(walkthroughLanguageDirection('ar')).toBe('rtl');
  });

  test('the persisted choice survives a reload and rejects anything else', () => {
    const values = new Map<string, string>();
    const storage = {
      getItem: (key: string) => values.get(key) ?? null,
      setItem: (key: string, value: string) => {
        values.set(key, value);
      },
    };
    expect(readPersistedWalkthroughLanguage(storage)).toBeUndefined();
    persistWalkthroughLanguage('ru', storage);
    expect(readPersistedWalkthroughLanguage(storage)).toBe('ru');
    persistWalkthroughLanguage('de', storage);
    expect(readPersistedWalkthroughLanguage(storage)).toBe('de');
    values.set('openchamber.walkthrough.language.v1', '"xx"');
    expect(readPersistedWalkthroughLanguage(storage)).toBeUndefined();
    values.set('openchamber.walkthrough.language.v1', 'not json');
    expect(readPersistedWalkthroughLanguage(storage)).toBeUndefined();
  });

  test('a missing storage reads nothing and writes nothing', () => {
    expect(readPersistedWalkthroughLanguage(undefined)).toBeUndefined();
    let thrown: unknown;
    try {
      persistWalkthroughLanguage('ru', undefined);
    } catch (error) {
      thrown = error;
    }
    expect(thrown).toBeUndefined();

    const globalWithWindow = globalThis as { window?: unknown };
    const previousWindow = globalWithWindow.window;
    globalWithWindow.window = {
      get localStorage(): Storage {
        throw new DOMException('blocked', 'SecurityError');
      },
    };
    try {
      expect(readPersistedWalkthroughLanguage()).toBeUndefined();
      persistWalkthroughLanguage('ru');
    } catch (error) {
      thrown = error;
    } finally {
      globalWithWindow.window = previousWindow;
    }
    expect(thrown).toBeUndefined();
  });
});
