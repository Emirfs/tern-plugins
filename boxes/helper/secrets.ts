/**
 * Where device keys and the firmware signing key live: the OS credential store (Windows Credential Manager,
 * macOS Keychain, libsecret) through `Bun.secrets`, service `tern-boxes`. Tests use the in-memory store.
 */
export interface SecretStore {
  get(name: string): Promise<string | null>;
  set(name: string, value: string): Promise<void>;
  delete(name: string): Promise<void>;
}

export const SECRET_SERVICE = "tern-boxes";

export function osSecretStore(service: string = SECRET_SERVICE): SecretStore {
  return {
    get: (name) => Bun.secrets.get({ service, name }),
    set: (name, value) => Bun.secrets.set({ service, name, value }),
    delete: async (name) => {
      await Bun.secrets.delete({ service, name });
    },
  };
}

export function memorySecretStore(initial: Record<string, string> = {}): SecretStore {
  const values = new Map(Object.entries(initial));
  return {
    get: async (name) => values.get(name) ?? null,
    set: async (name, value) => {
      values.set(name, value);
    },
    delete: async (name) => {
      values.delete(name);
    },
  };
}
