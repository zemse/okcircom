pragma circom 2.2.3;

// Witness-only functions: loops and returns under conditions unknown at compile time, recursion the
// reference only reaches at run time, and calls in a ternary arm it never evaluates.
function root(n) {
    if (n == 0) return 0;
    var r = 0;
    while (r * r < n) {
        r++;
    }
    if (r * r != n) return 0;
    return r;
}

function count(x) {
    var c = 0;
    for (var i = 0; i < 8; i++) {
        if ((x >> i) & 1 == 1) c++;
    }
    return c;
}

function steps(x, n) {
    if (x == 0) return n;
    return steps(x - 1, n + 1);
}

function pick(x) {
    return x == 0 ? 7 : pick(x - 1);
}

template FnWitness() {
    signal input a;
    signal output o;
    signal output c;
    signal output s;
    o <-- root(a);
    o * o === a;
    c <-- count(a) + steps(3, 1);
    s <-- a > 3 ? steps(a, 0) : pick(a);
    s * c === o;
}

component main = FnWitness();
