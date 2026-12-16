// Node module hooks for test.mjs: resolve GNOME Shell's gi:// and resource:///
// imports to stubs that test.mjs provides (globalThis.__stubs), and load the
// extension's .js files as ES modules.

// Named exports the extension reads from namespace-imported Shell modules
const namedExports = {
    'resource:///org/gnome/shell/extensions/extension.js': ['Extension', 'gettext'],
    'resource:///org/gnome/shell/ui/panelMenu.js': ['Button'],
    'resource:///org/gnome/shell/ui/main.js': ['panel', 'uiGroup', 'layoutManager', 'messageTray', 'notify'],
    'resource:///org/gnome/shell/misc/config.js': ['PACKAGE_VERSION'],
    'resource:///org/gnome/shell/ui/modalDialog.js': ['ModalDialog'],
};

export async function resolve (specifier, context, next) {
    if (specifier.startsWith('gi://') || specifier.startsWith('resource:///'))
        return { url: `stub:${specifier}`, shortCircuit: true };
    return next(specifier, context);
}

export async function load (url, context, next) {
    if (url.startsWith('stub:')) {
        const specifier = url.slice('stub:'.length);
        const lines = specifier.startsWith('gi://')
            ? [`export default globalThis.__stubs.gi(${JSON.stringify(specifier.slice('gi://'.length))});`]
            : (namedExports[specifier] ?? []).map(
                name => `export const ${name} = globalThis.__stubs.shell(${JSON.stringify(name)});`);
        return { format: 'module', shortCircuit: true, source: lines.join('\n') };
    }
    if (url.startsWith('file:') && url.endsWith('.js'))
        return { ...(await next(url, { ...context, format: 'module' })), format: 'module' };
    return next(url, context);
}
