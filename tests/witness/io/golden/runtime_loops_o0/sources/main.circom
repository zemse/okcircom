pragma circom 2.2.3;

// Loops whose bounds are only known at run time, in a template and in a function.
function sumOfSquares(n) {
    var s = 0;
    var i = 0;
    while (i < n) {
        s += i * i;
        i++;
    }
    return s;
}

function nested(n, m) {
    var s = 0;
    for (var i = 0; i < n; i++) {
        for (var j = i; j < m; j += 2) {
            s = s * 3 + i + j;
        }
    }
    return s;
}

template Loops() {
    signal input n;
    signal input m;
    signal output a;
    signal output b;
    signal output c;
    signal output d;
    signal output e[4];
    var acc = 1;
    for (var i = 0; i < n; i++) {
        acc = acc * 3 + i;
    }
    a <-- acc;
    b <-- sumOfSquares(m);
    var j = m;
    var steps = 0;
    while (j != 1) {
        if (j % 2 == 0) {
            j = j \ 2;
        } else {
            j = 3 * j + 1;
        }
        steps++;
    }
    c <-- steps;
    d <-- nested(n, m);
    // A known-bound loop whose body depends on an unknown bound.
    for (var k = 0; k < 4; k++) {
        var t = 0;
        for (var l = 0; l < n + k; l++) {
            t += l;
        }
        e[k] <-- t;
    }
}

component main = Loops();
