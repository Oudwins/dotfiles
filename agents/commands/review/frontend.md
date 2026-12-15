Also use the web-interface-guidelines skill.

## Errors

- when working with tailwind we should try to minimize arbitrary values. Instead we should look for existing alternatives even if they are not 100% exact. If that doesn't work update the tailwind config to support the new value. Using arbitrary values everywhere explodes the css bundle. So avoid w-[7px] instead use w-2 or whatever the equivalent value is
- **Use rem, not px.** Use rem for sizes, spacing, text and breakpoints so the site scales coherently with the user's font size. Borders and hairlines may stay px.
