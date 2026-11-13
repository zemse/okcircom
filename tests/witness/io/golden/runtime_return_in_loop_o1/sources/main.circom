pragma circom 2.2.3;

// `return` inside loops and under conditions that are only known at run time.
function firstDivisor(n) {
    for (var d = 2; d < 100; d++) {
        if (n % d == 0) {
            return d;
        }
    }
    return n;
}

function isqrt(n) {
    var i = 0;
    while (i <= n) {
        if (i * i >= n) {
            return i;
        }
        i++;
    }
    return 0;
}

function classify(x) {
    for (var i = 0; i < 3; i++) {
        for (var j = 0; j < 3; j++) {
            if (x == i * 3 + j) {
                return i * 10 + j;
            }
        }
    }
    if (x > 100) {
        return 1000;
    } else {
        return 2000;
    }
}

template ReturnInLoop() {
    signal input n;
    signal input x;
    signal output a;
    signal output b;
    signal output c;
    signal output d;
    a <-- firstDivisor(n);
    b <-- isqrt(n);
    c <-- classify(x);
    d <-- classify(n);
}

component main = ReturnInLoop();
