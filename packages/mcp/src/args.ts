/** Values of a repeated `--flag value` or `--flag=value` option, in order. */
export function getFlagValues(args: string[], flagName: string): string[] {
  const values: string[] = [];
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === flagName) {
      const next = args[i + 1];
      if (!next || next.startsWith('-')) {
        throw new Error(`Missing value for ${flagName}`);
      }
      values.push(next);
      i += 1;
    } else if (arg.startsWith(`${flagName}=`)) {
      values.push(arg.slice(flagName.length + 1));
    }
  }
  return values;
}
