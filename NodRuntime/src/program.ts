import { programID } from "./programID" with { type: "macro" };

/** Which Nod this is. The app compares it with the one it would start now. */
export const program: string = programID();
