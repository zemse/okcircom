pragma circom 2.2.3;

// Recursive and mutually calling functions evaluated at compile time.
function fact(n) {
    if (n <= 1) {
        return 1;
    }
    return n * fact(n - 1);
}

function fib(n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

function both(n) {
    return fact(n) + fib(n);
}

template Rec() {
    signal input a;
    signal output o[3];
    o[0] <== a * fact(10);
    o[1] <== a * fib(12);
    o[2] <== a * both(6);
}

component main = Rec();
