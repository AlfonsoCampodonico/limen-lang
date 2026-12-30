// Written by the API's program (api.typescript): do not edit.

export interface Todo {
  id: number;
  title: string;
  done: boolean;
}

export interface NewTodo {
  title: string;
}

export interface Change {
  title?: string;
  done?: boolean;
}

/** An answer that is not the one a method promises. */
export class ApiError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = "ApiError";
    this.status = status;
  }
}

export type Client = ReturnType<typeof client>;

/** The API at `base`: `init` goes with every request, and a method's own `init` over it. */
export function client(base = "", init: RequestInit = {}) {
  async function call<T>(method: string, path: string, own?: RequestInit, body?: unknown): Promise<T> {
    const headers = new Headers(init.headers);
    new Headers(own?.headers).forEach((value, name) => headers.set(name, value));
    const sent: RequestInit = { ...init, ...own, method, headers };
    if (body !== undefined) {
      headers.set("Content-Type", "application/json");
      sent.body = JSON.stringify(body);
    }
    const answer = await fetch(base.replace(/\/$/, "") + path, sent);
    if (!answer.ok) {
      const why = await answer.json().catch(() => null);
      throw new ApiError(answer.status, typeof why?.error === "string" ? why.error : answer.statusText);
    }
    return answer.status === 204 ? (undefined as T) : answer.json();
  }
  return {
    list: (init?: RequestInit): Promise<Todo[]> =>
      call("GET", `/api/todos`, init),
    add: (body: NewTodo, init?: RequestInit): Promise<Todo> =>
      call("POST", `/api/todos`, init, body),
    change: (id: string | number, body: Change, init?: RequestInit): Promise<Todo> =>
      call("PATCH", `/api/todos/${encodeURIComponent(id)}`, init, body),
    remove: (id: string | number, init?: RequestInit): Promise<void> =>
      call("DELETE", `/api/todos/${encodeURIComponent(id)}`, init),
    /** The methods that only read, with the place of `init` in each: for limen-lang/react and limen-lang/vue. */
    $reads: { list: 0 },
  };
}
