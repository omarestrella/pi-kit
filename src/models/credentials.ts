import type { Credential, CredentialStore } from "@earendil-works/pi-ai";

/** Where saved credentials live: the Keychain on the device, a map in tests. */
export type CredentialVault = {
  read(providerId: string): string | null;
  save(providerId: string, credential: string | null): void;
  /**
   * Refreshes and saves a sign-in, and returns it as JSON. The app does this
   * because it can have several agents open: they share one refresh token that
   * works once.
   */
  refresh(providerId: string): Promise<string>;
};

/**
 * pi-ai's credential store over the device's vault, where the app saves API
 * keys and sign-ins.
 */
export function vaultCredentialStore(
  vault: CredentialVault,
  providerIds: readonly string[],
): CredentialStore {
  const read = (providerId: string): Credential | undefined => {
    const saved = vault.read(providerId);

    if (!saved) {
      return undefined;
    }

    try {
      return JSON.parse(saved) as Credential;
    } catch {
      return undefined;
    }
  };

  // A refresh reads, changes and saves one provider's credential at a time.
  const pending = new Map<string, Promise<unknown>>();

  return {
    async read(providerId) {
      return read(providerId);
    },
    async list() {
      return providerIds.flatMap((providerId) => {
        const credential = read(providerId);

        return credential ? [{ providerId, type: credential.type }] : [];
      });
    },
    async modify(providerId, change) {
      const previous = pending.get(providerId) ?? Promise.resolve();
      const next = previous.then(async () => {
        const changed = await change(read(providerId));
        const current = read(providerId);

        // pi-ai returns undefined to leave the credential as it is.
        if (changed === undefined || JSON.stringify(changed) === JSON.stringify(current)) {
          return current;
        }

        vault.save(providerId, JSON.stringify(changed));

        return changed;
      });

      pending.set(
        providerId,
        next.catch(() => undefined),
      );

      return next;
    },
    async delete(providerId) {
      vault.save(providerId, null);
    },
  };
}
