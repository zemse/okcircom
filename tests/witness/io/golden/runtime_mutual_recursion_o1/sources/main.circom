pragma circom 2.2.3;

// Mutual recursion, recursion inside loops and functions calling functions at run time, with asserts.
function isEven(n) {
    if (n == 0) {
        return 1;
    }
    return isOdd(n - 1);
}

function isOdd(n) {
    if (n == 0) {
        return 0;
    }
    return isEven(n - 1);
}

function ackermann(m, n) {
    if (m == 0) {
        return n + 1;
    }
    if (n == 0) {
        return ackermann(m - 1, 1);
    }
    return ackermann(m - 1, ackermann(m, n - 1));
}

function digits(n) {
    var count = 0;
    while (n > 0) {
        n = n \ 10;
        count++;
    }
    assert(count < 80);
    return count;
}

template Mutual() {
    signal input n;
    signal input m;
    signal output e;
    signal output a;
    signal output d[3];
    e <-- isEven(n);
    a <-- ackermann(m, 2);
    for (var i = 0; i < 3; i++) {
        d[i] <-- digits(n * (i + 1) ** 20);
    }
    assert(n < 1000);
}

component main = Mutual();
