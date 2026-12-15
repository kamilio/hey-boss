import init, {generate_private_key, public_key} from './pkg/hey_tunnel.js';

/** One durable WireGuard identity per website origin. Never regenerated on error. */
export async function getIdentity() {
  await init();
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('hey-tunnel', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('keys');
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const database = open.result;
      const transaction = database.transaction('keys', 'readwrite');
      const store = transaction.objectStore('keys');
      const read = store.get('wireguard');
      let identity;
      transaction.oncomplete = () => { database.close(); resolve(identity); };
      transaction.onabort = () => { database.close(); reject(transaction.error || new Error('Cannot save browser identity')); };
      read.onsuccess = () => {
        try {
          const private_key = read.result ?? generate_private_key();
          identity = {private_key, public_key: public_key(private_key)};
          if (!read.result) store.add(private_key, 'wireguard');
        } catch (error) { transaction.abort(); reject(error); }
      };
    };
  });
}

// WireGuard endpoint roaming makes concurrent use of one peer identity unsafe.
export async function lockIdentity(privateKey) {
  if (!navigator.locks) throw new Error('This browser needs Web Locks support for the tunnel');
  let release;
  let held;
  await new Promise((resolve, reject) => {
    held = navigator.locks.request(`hey-tunnel:${public_key(privateKey)}`, {ifAvailable: true}, async lock => {
      if (!lock) { reject(new Error('This browser identity is already connected in another tab')); return; }
      await new Promise(done => { release = done; resolve(); });
    });
    held.catch(reject);
  });
  return () => { release(); return held; };
}
