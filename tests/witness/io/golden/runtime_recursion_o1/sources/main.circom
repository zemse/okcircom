pragma circom 2.2.3;

// Recursion whose depth is only known at run time, next to the same functions on known arguments.
function fib(n) {
    if (n < 2) {
        return n;
    }
    return fib(n - 1) + fib(n - 2);
}

function gcd(a, b) {
    if (b == 0) {
        return a;
    }
    return gcd(b, a % b);
}

function power(base, e) {
    if (e == 0) {
        return 1;
    }
    var half = power(base, e \ 2);
    if (e % 2 == 1) {
        return half * half * base;
    }
    return half * half;
}

template Recursion() {
    signal input n;
    signal input a;
    signal input b;
    signal output f;
    signal output g;
    signal output h;
    signal output k;
    f <-- fib(n);
    g <-- gcd(a, b);
    h <-- power(a, n);
    k <== fib(10) * n;
}

component main = Recursion();
