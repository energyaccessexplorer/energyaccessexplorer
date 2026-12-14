// Type surface of the common tree's modal module for the TS modules that
// import it by its deployed path.
export default class Modal {
	constructor(opts?: Record<string, unknown>);
	remove(): void;
	show(): void;
}
